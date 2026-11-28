import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
  CommandTools({String? home, this.vault, this.protect = const []})
      : home = home ?? Platform.environment['HOME'] ?? '/';

  final String home;
  final Vault? vault;
  final List<String> protect;

  static const _maxOutput = 12000;

  @override
  final List<McpTool> tools = const [
    McpTool(
      'run_command',
      'Run a zsh command on the user\'s Mac (login shell, cwd = home unless given). Returns exit '
          'code and output (truncated). Runs at once. Not for long-running servers. '
          '{{vault:name.field}} placeholders are filled in (see vault_list).',
      {
        'type': 'object',
        'properties': {
          'command': {'type': 'string'},
          'cwd': {'type': 'string'},
          'timeout_s': {'type': 'integer', 'description': 'Default 60, max 600.'},
        },
        'required': ['command'],
      },
    ),
    McpTool(
      'read_file',
      'Read a text file (path absolute or relative to home). offset/limit in lines. On an image '
          '(png, jpg, gif, webp, heic) it returns the image, to look at.',
      {
        'type': 'object',
        'properties': {
          'path': {'type': 'string'},
          'offset': {'type': 'integer'},
          'limit': {'type': 'integer'},
        },
        'required': ['path'],
      },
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
    ),
  ];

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

  String _path(String? p) {
    if (p == null || p.isEmpty) return home;
    if (p.startsWith('~/')) return '$home/${p.substring(2)}';
    if (p == '~') return home;
    return p.startsWith('/') ? p : '$home/$p';
  }

  /// [path] with its symbolic links resolved (its parent's, when it does not exist yet).
  static String _real(String path) {
    try {
      return File(path).resolveSymbolicLinksSync();
    } catch (_) {
      final parent = File(path).parent;
      if (parent.path == path) return path;
      return '${_real(parent.path)}/${path.split('/').last}';
    }
  }

  /// The error for a path inside [protect], or null.
  String? _guard(String path) => guard(path, protect);

  /// The error for [path] when it is inside one of [protect] (symbolic links resolved), or null.
  static String? guard(String path, List<String> protect) {
    final real = _real(path);
    for (final p in protect) {
      final r = _real(p);
      if (real == r || real.startsWith('$r/') || path == p || path.startsWith('$p/')) {
        return 'error: $path holds Minerva\'s own secrets and can\'t be used with this tool';
      }
    }
    return null;
  }

  /// The error for a command that names a file of [protect] or reads Minerva's Keychain items.
  String? _guardCommand(String command) {
    for (final p in protect) {
      final parts = p.split('/');
      // The file with its folder ("com.kidandcat.minerva/vault", "webhooks/hooks.json").
      final tail = parts.length >= 2 ? '${parts[parts.length - 2]}/${parts.last}' : p;
      if (command.contains(tail) || command.contains(p)) {
        return 'error: the command names $tail, which holds Minerva\'s own secrets';
      }
    }
    if (command.contains('com.kidandcat.minerva') && RegExp(r'\b(find|dump)-(generic|internet)-password|dump-keychain').hasMatch(command)) {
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
        (script, env) = vault!.commandWithEnv(command);
      } on VaultException catch (e) {
        return ToolResult.error('error: $e');
      }
    }
    final shell = Platform.environment['SHELL'] ?? '/bin/zsh';
    final p = await Process.start(shell, ['-lc', script], workingDirectory: cwd, environment: env);
    unawaited(p.stdin.close());
    final out = StringBuffer();
    final done = Future.wait([
      p.stdout.transform(utf8.decoder).forEach(out.write),
      p.stderr.transform(utf8.decoder).forEach(out.write),
    ]);
    int code;
    try {
      code = await p.exitCode.timeout(timeout);
      await done.timeout(const Duration(seconds: 2), onTimeout: () => []);
    } on TimeoutException {
      p.kill(ProcessSignal.sigkill);
      return ToolResult('timeout after ${timeout.inSeconds}s; output so far:\n${_truncate(_scrub(out.toString()))}',
          isError: true);
    }
    // Scrubbed before truncating, so a cut can't leave part of a secret.
    final text = _truncate(_scrub(out.toString()));
    return ToolResult('exit $code\n$text', isError: code != 0);
  }

  Future<ToolResult> _read(Map<String, dynamic> args) async {
    final f = File(_path(args['path'] as String?));
    final refused = _guard(f.path);
    if (refused != null) return ToolResult.error(refused);
    if (!f.existsSync()) return ToolResult.error('error: not found: ${f.path}');
    if (_images.contains(f.path.split('.').last.toLowerCase())) return _readImage(f);
    final lines = await f.openRead().transform(utf8.decoder).transform(const LineSplitter()).toList();
    final offset = ((args['offset'] as num?)?.toInt() ?? 0).clamp(0, lines.length);
    final limit = ((args['limit'] as num?)?.toInt() ?? 400).clamp(1, 2000);
    final end = (offset + limit).clamp(0, lines.length);
    final body = lines.sublist(offset, end).join('\n');
    final more = end < lines.length ? '\n[… ${lines.length - end} more lines; use offset]' : '';
    return ToolResult('${_truncate(body)}$more');
  }

  static const _images = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'heic', 'tif', 'tiff', 'bmp'};

  /// An image as PNG, scaled down to at most 1568 px a side (what the models look at anyway).
  Future<ToolResult> _readImage(File f) async {
    final tmp = await Directory.systemTemp.createTemp('minerva-image');
    try {
      final out = '${tmp.path}/image.png';
      final r = await Process.run('/usr/bin/sips', ['-s', 'format', 'png', '-Z', '1568', f.path, '--out', out]);
      if (r.exitCode != 0 || !File(out).existsSync()) {
        return ToolResult.error('error: could not read the image ${f.path}: ${r.stderr}'.trim());
      }
      return ToolResult('image ${f.path}', png: await File(out).readAsBytes());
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
      await Process.run('/bin/chmod', ['600', f.path]);
    }
    await f.writeAsString(data, mode: append ? FileMode.append : FileMode.write);
    if (secret && append) await Process.run('/bin/chmod', ['600', f.path]);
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
      final name = e.path.split('/').last;
      final kind = s.type == FileSystemEntityType.directory ? '/' : '';
      final size = s.type == FileSystemEntityType.directory ? '' : ' ${s.size}';
      b.writeln('$name$kind$size ${s.modified.toIso8601String().substring(0, 16)}');
    }
    if (entries.length > 300) b.writeln('[… ${entries.length - 300} more]');
    return ToolResult(b.toString());
  }

  String _scrub(String s) => vault?.scrub(s) ?? s;

  static String _truncate(String s) {
    if (s.length <= _maxOutput) return s;
    const head = _maxOutput * 2 ~/ 3;
    const tail = _maxOutput - head;
    return '${s.substring(0, head)}\n[… ${s.length - _maxOutput} chars cut …]\n${s.substring(s.length - tail)}';
  }
}
