import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart' show Sha256;

/// Operating system categories used by [HostPlatform] helpers so macOS, Linux and Windows
/// behavior can be tested deterministically on any host.
enum HostOs { macos, linux, windows, android, ios, other }

/// Cross-platform desktop host primitives (shell, PATH, file permissions, clipboard, browser open,
/// hashing, archive extraction, process tree termination).
///
/// Pure path/shell/lookup helpers accept optional [os], [env] and [fileExists] overrides for unit
/// tests. On macOS every method keeps the existing native behavior verbatim.
abstract final class HostPlatform {
  /// The host operating system this process is running on.
  static HostOs get currentOs {
    if (Platform.isMacOS) return HostOs.macos;
    if (Platform.isLinux) return HostOs.linux;
    if (Platform.isWindows) return HostOs.windows;
    if (Platform.isAndroid) return HostOs.android;
    if (Platform.isIOS) return HostOs.ios;
    return HostOs.other;
  }

  /// True on desktop hosts (macOS, Linux, Windows).
  static bool isDesktop([HostOs? os]) {
    final target = os ?? currentOs;
    return target == HostOs.macos || target == HostOs.linux || target == HostOs.windows;
  }

  /// True on POSIX hosts where `chmod` and `:` PATH separators apply.
  static bool isPosix([HostOs? os]) => (os ?? currentOs) != HostOs.windows;

  /// Human-readable device label used in prompts and tool descriptions.
  static String deviceLabel([HostOs? os]) => switch (os ?? currentOs) {
        HostOs.macos => 'Mac',
        HostOs.linux => 'Linux PC',
        HostOs.windows => 'Windows PC',
        _ => 'computer',
      };

  /// Human-readable shell label used in prompts and tool descriptions.
  static String shellLabel([HostOs? os]) => switch (os ?? currentOs) {
        HostOs.macos => 'zsh',
        HostOs.linux => 'bash',
        HostOs.windows => 'PowerShell',
        _ => 'shell',
      };

  /// Example command hint for opening URLs or apps from `run_command`.
  static String openCommandHint([HostOs? os]) => switch (os ?? currentOs) {
        HostOs.macos => 'open URL, open -a App',
        HostOs.linux => 'xdg-open URL, gtk-launch App',
        HostOs.windows => 'Start-Process URL, Start-Process App',
        _ => 'open URL',
      };

  /// Example command hint for muting desktop audio output from `run_command`.
  static String muteVolumeHint([HostOs? os]) => switch (os ?? currentOs) {
        HostOs.macos => "osascript -e 'set volume output volume 0'",
        HostOs.linux => 'pactl set-sink-mute @DEFAULT_SINK@ 1',
        HostOs.windows => '(New-Object -ComObject WScript.Shell).SendKeys([char]173)',
        _ => 'mute audio output',
      };

  /// Concise shell examples for computer-use prompts.
  static String computerShellHint([HostOs? os]) => switch (os ?? currentOs) {
        HostOs.macos => 'open -a, osascript',
        HostOs.linux => 'xdg-open, pactl',
        HostOs.windows => 'Start-Process',
        _ => 'open',
      };

  /// Primary shortcut modifier key name for desktop keyboard hints.
  static String primaryModifier([HostOs? os]) => (os ?? currentOs) == HostOs.macos ? 'cmd' : 'ctrl';

  /// Separator between directories in `PATH` (`;` on Windows, `:` on POSIX).
  static String pathListSeparator([HostOs? os]) => (os ?? currentOs) == HostOs.windows ? ';' : ':';

  /// Reads `PATH` from [env] case-insensitively (Windows commonly uses `Path`).
  static String pathValue(Map<String, String> env) {
    final direct = env['PATH'];
    if (direct != null) return direct;
    for (final entry in env.entries) {
      if (entry.key.toUpperCase() == 'PATH') return entry.value;
    }
    return '';
  }

  /// Whether [p] contains a POSIX (`/`) or Windows (`\\`) directory separator.
  static bool hasPathSeparator(String p) => p.contains('/') || p.contains(r'\');

  /// Whether spawning [executable] requires a shell wrapper (`.cmd`/`.bat` shims on Windows).
  static bool needsShell(String executable, {HostOs? os}) {
    if ((os ?? currentOs) != HostOs.windows) return false;
    final lower = executable.toLowerCase();
    return lower.endsWith('.cmd') || lower.endsWith('.bat');
  }

  /// The current user's home directory.
  static String homeDir({HostOs? os, Map<String, String>? env}) {
    final target = os ?? currentOs;
    final e = env ?? Platform.environment;
    if (target == HostOs.windows) {
      final profile = e['USERPROFILE']?.trim();
      if (profile != null && profile.isNotEmpty) return profile;
      final drive = e['HOMEDRIVE']?.trim() ?? '';
      final path = e['HOMEPATH']?.trim() ?? '';
      if (drive.isNotEmpty && path.isNotEmpty) return '$drive$path';
      final home = e['HOME']?.trim();
      if (home != null && home.isNotEmpty) return home;
      return r'C:\';
    }
    final home = e['HOME']?.trim();
    return (home != null && home.isNotEmpty) ? home : '/';
  }

  /// Whether [p] is an absolute filesystem path on [os].
  static bool isAbsolutePath(String p, {HostOs? os}) {
    if (p.isEmpty) return false;
    final target = os ?? currentOs;
    if (target == HostOs.windows) {
      return p.startsWith('/') ||
          p.startsWith(r'\') ||
          RegExp(r'^[A-Za-z]:[/\\]').hasMatch(p);
    }
    return p.startsWith('/');
  }

  /// Resolves [p] against [home], expanding `~`, `~/...` (and `~\...` on Windows).
  static String resolvePath(String? p, {required String home, HostOs? os}) {
    if (p == null || p.isEmpty) return home;
    final target = os ?? currentOs;
    final sep = target == HostOs.windows ? r'\' : '/';
    final cleanHome = home.length > 1 ? home.replaceFirst(RegExp(r'[/\\]+$'), '') : home;
    if (p == '~') return cleanHome;
    if (p.startsWith('~/') || (target == HostOs.windows && p.startsWith(r'~\'))) {
      return '$cleanHome$sep${p.substring(2)}';
    }
    if (isAbsolutePath(p, os: target)) return p;
    return '$cleanHome$sep$p';
  }

  /// Final path component of [p], handling both `/` and `\`.
  static String baseName(String p) {
    final trimmed = p.replaceFirst(RegExp(r'[/\\]+$'), '');
    if (trimmed.isEmpty) return p;
    final parts = trimmed.split(RegExp(r'[/\\]'));
    return parts.last;
  }

  /// Command shell invocation for running a shell script snippet on [os].
  static ({String executable, List<String> args}) commandShell(
    String script, {
    HostOs? os,
    Map<String, String>? env,
    bool Function(String)? fileExists,
  }) {
    final target = os ?? currentOs;
    final e = env ?? Platform.environment;
    final exists = fileExists ?? (String p) => File(p).existsSync();
    if (target == HostOs.windows) {
      final path = pathValue(e);
      final pwsh = findExecutable('pwsh', path, os: target, env: e, fileExists: exists);
      return (
        executable: pwsh ?? 'powershell.exe',
        args: ['-NoProfile', '-NonInteractive', '-Command', script],
      );
    }
    final envShell = e['SHELL']?.trim();
    if (envShell != null && envShell.isNotEmpty) {
      return (executable: envShell, args: ['-lc', script]);
    }
    if (target == HostOs.macos) {
      return (executable: '/bin/zsh', args: ['-lc', script]);
    }
    final fallback = exists('/bin/bash') ? '/bin/bash' : '/bin/sh';
    return (executable: fallback, args: ['-lc', script]);
  }

  /// Finds [cmd] on [path] or in common OS-specific install directories, else null.
  static String? findExecutable(
    String cmd,
    String path, {
    HostOs? os,
    Map<String, String>? env,
    bool Function(String)? fileExists,
  }) {
    final target = os ?? currentOs;
    final e = env ?? Platform.environment;
    final exists = fileExists ?? (String p) => File(p).existsSync();
    final sep = pathListSeparator(target);
    final home = homeDir(os: target, env: e);
    final pathSep = target == HostOs.windows ? r'\' : '/';

    final extraDirs = switch (target) {
      HostOs.macos => <String>[
          '$home/.local/bin',
          '/opt/homebrew/bin',
          '/usr/local/bin',
        ],
      HostOs.linux => <String>[
          '$home/.local/bin',
          '/usr/local/bin',
          '/usr/bin',
          '/bin',
          '/snap/bin',
        ],
      HostOs.windows => <String>[
          '$home\\.local\\bin',
          if ((e['APPDATA'] ?? '').isNotEmpty) '${e['APPDATA']}\\npm',
          if ((e['LOCALAPPDATA'] ?? '').isNotEmpty) '${e['LOCALAPPDATA']}\\Programs',
        ],
      _ => const <String>[],
    };

    final candidates = <String>[cmd];
    if (target == HostOs.windows && !cmd.contains('.')) {
      final exts = (e['PATHEXT'] ?? '.EXE;.CMD;.BAT;.COM')
          .split(';')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty);
      candidates
        ..clear()
        ..addAll([for (final ext in exts) '$cmd${ext.toLowerCase()}'])
        ..add(cmd);
    }

    for (final rawDir in [...path.split(sep), ...extraDirs]) {
      final dir = rawDir.trim().replaceFirst(RegExp(r'[/\\]+$'), '');
      if (dir.isEmpty) continue;
      for (final name in candidates) {
        final full = '$dir$pathSep$name';
        if (exists(full)) return full;
      }
    }
    return null;
  }

  /// Login-shell environment for launching agent CLIs, stripped of inherited Claude Code vars.
  static Future<Map<String, String>> loginEnvironment({HostOs? os}) async {
    final target = os ?? currentOs;
    final env = <String, String>{};
    if (target == HostOs.windows) {
      env.addAll(Platform.environment);
      env.removeWhere((k, _) => k.toUpperCase().startsWith('CLAUDE'));
      return env;
    }
    final defaultShell = target == HostOs.macos
        ? '/bin/zsh'
        : (File('/bin/bash').existsSync() ? '/bin/bash' : '/bin/sh');
    final shell = Platform.environment['SHELL'] ?? defaultShell;
    try {
      final r = await Process.run(shell, ['-lc', 'env -0'], stdoutEncoding: utf8);
      for (final entry in (r.stdout as String).split('\x00')) {
        final i = entry.indexOf('=');
        if (i <= 0) continue;
        env[entry.substring(0, i)] = entry.substring(i + 1);
      }
    } catch (_) {
      // Fall back to inherited environment below.
    }
    if (env.isEmpty) env.addAll(Platform.environment);
    env.removeWhere((k, _) => k.startsWith('CLAUDE') || k == 'CLAUDECODE');
    env['PATH'] ??= '/usr/bin:/bin:/usr/sbin:/sbin';
    return env;
  }

  /// Default path for the service/app log file.
  static String defaultLogPath({HostOs? os, Map<String, String>? env}) {
    final target = os ?? currentOs;
    final e = env ?? Platform.environment;
    final home = homeDir(os: target, env: e);
    return switch (target) {
      HostOs.macos => '$home/Library/Logs/Minerva.log',
      HostOs.linux => '${(e['XDG_STATE_HOME']?.trim().isNotEmpty == true) ? e['XDG_STATE_HOME']!.trim() : '$home/.local/state'}/minerva/Minerva.log',
      HostOs.windows => '${(e['LOCALAPPDATA']?.trim().isNotEmpty == true) ? e['LOCALAPPDATA']!.trim() : '$home\\AppData\\Local'}\\Minerva\\Logs\\Minerva.log',
      _ => '$home/Minerva.log',
    };
  }

  /// Executable name of the bundled `minerva-webhooks` Go helper on [os].
  static String webhookHelperName([HostOs? os]) =>
      (os ?? currentOs) == HostOs.windows ? 'minerva-webhooks.exe' : 'minerva-webhooks';

  static String _posixBin(String name) {
    for (final p in ['/bin/$name', '/usr/bin/$name']) {
      if (File(p).existsSync()) return p;
    }
    return name;
  }

  static String _windowsSystemBin(
    String name, {
    Map<String, String>? env,
    bool Function(String)? fileExists,
  }) {
    final e = env ?? Platform.environment;
    final exists = fileExists ?? (String p) => File(p).existsSync();
    final root = (e['SystemRoot'] ?? e['SYSTEMROOT'] ?? e['WINDIR'] ?? '').trim();
    if (root.isNotEmpty) {
      final cleanRoot = root.replaceFirst(RegExp(r'[/\\]+$'), '');
      final candidate = '$cleanRoot\\System32\\$name.exe';
      if (exists(candidate)) return candidate;
    }
    return '$name.exe';
  }

  static String? _cachedWindowsPrincipal;
  static bool _resolvedWindowsPrincipal = false;

  /// Extracts a Windows user SID from `whoami /user /fo csv /nh` output, or null.
  static String? parseWhoamiUserSid(String output) =>
      RegExp(r'S-1-\d+(?:-\d+)+').firstMatch(output)?.group(0);

  /// Formats the Windows owner principal for `icacls` (`*S-1-...` SID preferred, else `DOMAIN\user`).
  static String? windowsOwnerPrincipal({String? sid, Map<String, String>? env}) {
    final cleanSid = sid?.trim() ?? '';
    if (cleanSid.isNotEmpty) {
      return cleanSid.startsWith('*') ? cleanSid : '*$cleanSid';
    }
    final e = env ?? Platform.environment;
    final user = e['USERNAME']?.trim() ?? '';
    if (user.isEmpty) return null;
    final domain = e['USERDOMAIN']?.trim() ?? '';
    return domain.isNotEmpty ? '$domain\\$user' : user;
  }

  /// Arguments for `icacls.exe` restricting [path] to [principal] alone.
  static List<String> windowsRestrictArgs(
    String path,
    String principal, {
    required bool isDirectory,
  }) =>
      [path, '/inheritance:r', '/grant:r', '$principal:${isDirectory ? '(OI)(CI)(F)' : '(F)'}'];

  /// Arguments for `icacls.exe` resetting inherited ACLs under [path].
  static List<String> windowsResetArgs(String path) => [path, '/reset', '/T', '/C', '/Q'];

  static Future<String?> _resolveWindowsPrincipal({
    Future<ProcessResult> Function(String, List<String>)? runProcess,
    Map<String, String>? env,
  }) async {
    final useCache = runProcess == null && env == null;
    if (useCache && _resolvedWindowsPrincipal) return _cachedWindowsPrincipal;
    String? sid;
    try {
      final whoami = runProcess == null ? _windowsSystemBin('whoami', env: env) : 'whoami.exe';
      final run = runProcess ?? (String exe, List<String> args) => Process.run(exe, args);
      final r = await run(whoami, const ['/user', '/fo', 'csv', '/nh']);
      if (r.exitCode == 0) {
        sid = parseWhoamiUserSid('${r.stdout}');
      }
    } catch (_) {
      // Fall back to environment variables below.
    }
    final resolved = windowsOwnerPrincipal(sid: sid, env: env);
    if (useCache) {
      _cachedWindowsPrincipal = resolved;
      _resolvedWindowsPrincipal = true;
    }
    return resolved;
  }

  /// Restricts Windows ACLs on [path] to the current user alone using `icacls.exe`.
  static Future<ProcessResult> restrictWindowsPath(
    String path, {
    required bool isDirectory,
    Future<ProcessResult> Function(String, List<String>)? runProcess,
    String? principal,
    Map<String, String>? env,
  }) async {
    final who = principal ?? await _resolveWindowsPrincipal(runProcess: runProcess, env: env);
    if (who == null || who.isEmpty) {
      return ProcessResult(0, 1, '', 'could not determine Windows user principal for icacls');
    }
    final icacls = runProcess == null ? _windowsSystemBin('icacls', env: env) : 'icacls.exe';
    final run = runProcess ?? (String exe, List<String> args) => Process.run(exe, args);
    return run(icacls, windowsRestrictArgs(path, who, isDirectory: isDirectory));
  }

  /// Restricts Windows ACLs on [dir] to the current user and resets direct children to inherit it.
  static Future<ProcessResult> tightenWindowsTree(
    String dir, {
    Future<ProcessResult> Function(String, List<String>)? runProcess,
    String? principal,
    Map<String, String>? env,
    List<String>? children,
  }) async {
    final root = await restrictWindowsPath(
      dir,
      isDirectory: true,
      runProcess: runProcess,
      principal: principal,
      env: env,
    );
    if (root.exitCode != 0) return root;
    final entries = children ??
        (Directory(dir).existsSync()
            ? Directory(dir).listSync(followLinks: false).map((e) => e.path).toList()
            : const <String>[]);
    final icacls = runProcess == null ? _windowsSystemBin('icacls', env: env) : 'icacls.exe';
    final run = runProcess ?? (String exe, List<String> args) => Process.run(exe, args);
    for (final child in entries) {
      final r = await run(icacls, windowsResetArgs(child));
      if (r.exitCode != 0) return r;
    }
    return root;
  }

  /// Applies POSIX `chmod` to [paths], or owner-only `icacls` ACLs on Windows.
  static Future<bool> chmod(String mode, List<String> paths, {bool recursive = false}) async {
    if (paths.isEmpty) return true;
    if (!isPosix()) {
      for (final p in paths) {
        final isDir = FileSystemEntity.isDirectorySync(p);
        final r = recursive && isDir
            ? await tightenWindowsTree(p)
            : await restrictWindowsPath(p, isDirectory: isDir);
        if (r.exitCode != 0) return false;
      }
      return true;
    }
    final args = <String>[if (recursive) '-R', mode, ...paths];
    final r = await Process.run(_posixBin('chmod'), args);
    return r.exitCode == 0;
  }

  /// Applies POSIX `chmod` (or Windows owner-only `icacls` ACLs) strictly, throwing [onError].
  static Future<void> chmodStrict(
    String mode,
    String path, {
    required Exception Function(String stderr) onError,
  }) async {
    if (!isPosix()) {
      final r = await restrictWindowsPath(path, isDirectory: FileSystemEntity.isDirectorySync(path));
      if (r.exitCode != 0) {
        final err = '${r.stderr}'.trim();
        throw onError(err.isNotEmpty ? err : '${r.stdout}'.trim());
      }
      return;
    }
    final r = await Process.run(_posixBin('chmod'), [mode, path]);
    if (r.exitCode != 0) throw onError('${r.stderr}'.trim());
  }

  /// Sets mode 0600 on [path] on POSIX hosts, or owner-only ACLs on Windows.
  static Future<bool> restrictFile(String path) async {
    if (!isPosix()) {
      return (await restrictWindowsPath(path, isDirectory: false)).exitCode == 0;
    }
    return chmod('600', [path]);
  }

  /// Sets mode 0700 on [paths] on POSIX hosts, or owner-only inheritable ACLs on Windows.
  static Future<bool> restrictDirs(List<String> paths) async {
    if (!isPosix()) {
      for (final p in paths) {
        if ((await restrictWindowsPath(p, isDirectory: true)).exitCode != 0) return false;
      }
      return true;
    }
    return chmod('700', paths);
  }

  /// Removes group and other permissions recursively under [dir] (or hardens ACLs on Windows).
  static Future<ProcessResult?> tightenTree(String dir) async {
    if (!isPosix()) return tightenWindowsTree(dir);
    return Process.run(_posixBin('chmod'), ['-R', 'go-rwx', dir]);
  }

  /// Terminates a spawned [Process] cleanly (closing stdin and killing the full process tree on
  /// Windows so `.cmd`/`.bat` shims do not leave orphaned child processes).
  static void stopProcess(Process? p) {
    if (p == null) return;
    try {
      unawaited(p.stdin.close().catchError((_) {}));
    } catch (_) {}
    if (Platform.isWindows) {
      unawaited(killProcessTree(p));
    } else {
      try {
        p.kill();
      } catch (_) {}
    }
  }

  /// Kills [p] and any descendant processes it spawned.
  static Future<void> killProcessTree(Process p) async {
    final root = p.pid;
    if (Platform.isWindows) {
      try {
        await Process.run('taskkill', ['/PID', '$root', '/T', '/F'])
            .timeout(const Duration(seconds: 3));
      } catch (_) {}
      try {
        p.kill();
      } catch (_) {}
      return;
    }
    try {
      final r = await Process.run(_posixBin('ps'), ['-eo', 'pid=,ppid='])
          .timeout(const Duration(seconds: 2));
      if (r.exitCode == 0) {
        final children = <int, List<int>>{};
        for (final line in '${r.stdout}'.split('\n')) {
          final parts = line.trim().split(RegExp(r'\s+'));
          if (parts.length != 2) continue;
          final pid = int.tryParse(parts[0]);
          final ppid = int.tryParse(parts[1]);
          if (pid != null && ppid != null) {
            (children[ppid] ??= []).add(pid);
          }
        }
        final order = <int>[];
        final stack = <int>[root];
        final seen = <int>{root};
        while (stack.isNotEmpty) {
          final cur = stack.removeLast();
          for (final child in children[cur] ?? const <int>[]) {
            if (seen.add(child)) {
              order.add(child);
              stack.add(child);
            }
          }
        }
        for (final pid in order.reversed) {
          try {
            Process.killPid(pid, ProcessSignal.sigkill);
          } catch (_) {}
        }
      }
    } catch (_) {}
    try {
      p.kill(ProcessSignal.sigkill);
    } catch (_) {}
  }

  /// Reads plain text from the desktop clipboard.
  static Future<String> readClipboard() async {
    if (Platform.isMacOS) {
      final r = await Process.run('/usr/bin/pbpaste', const [],
          environment: const {'LANG': 'en_US.UTF-8'}, stdoutEncoding: utf8, stderrEncoding: utf8);
      if (r.exitCode != 0) {
        throw ProcessException('/usr/bin/pbpaste', const [], '${r.stderr}', r.exitCode);
      }
      return '${r.stdout}';
    }
    if (Platform.isWindows) {
      final r = await Process.run(
        'powershell.exe',
        const ['-NoProfile', '-NonInteractive', '-Command', 'Get-Clipboard -Raw'],
        stdoutEncoding: utf8,
        stderrEncoding: utf8,
      );
      if (r.exitCode != 0) {
        throw ProcessException('powershell.exe', const ['Get-Clipboard'], '${r.stderr}', r.exitCode);
      }
      return '${r.stdout}';
    }
    final path = pathValue(Platform.environment);
    for (final (cmd, args) in const [
      ('wl-paste', ['--no-newline']),
      ('xclip', ['-o', '-selection', 'clipboard']),
      ('xsel', ['-ob']),
    ]) {
      final exe = findExecutable(cmd, path);
      if (exe == null) continue;
      final r = await Process.run(exe, args, stdoutEncoding: utf8, stderrEncoding: utf8);
      if (r.exitCode == 0) return '${r.stdout}';
    }
    throw const ProcessException(
      'clipboard',
      [],
      'no clipboard tool found (install wl-clipboard, xclip or xsel)',
      127,
    );
  }

  /// Opens [link] in the user's default browser.
  static Future<ProcessResult> openUrl(Uri link) {
    final url = link.toString();
    if (Platform.isMacOS) return Process.run('/usr/bin/open', [url]);
    if (Platform.isWindows) return Process.run('rundll32', ['url.dll,FileProtocolHandler', url]);
    return Process.run('xdg-open', [url]);
  }

  /// Hex SHA-256 of the file at [path].
  static Future<String> sha256Of(String path) async {
    if (Platform.isMacOS) {
      final r = await Process.run('/usr/bin/shasum', ['-a', '256', path]);
      if (r.exitCode != 0) throw ProcessException('shasum', [path], '${r.stderr}', r.exitCode);
      return '${r.stdout}'.split(' ').first.trim().toLowerCase();
    }
    if (Platform.isLinux) {
      final exe = findExecutable('sha256sum', pathValue(Platform.environment));
      if (exe != null) {
        final r = await Process.run(exe, [path]);
        if (r.exitCode == 0) return '${r.stdout}'.split(RegExp(r'\s+')).first.trim().toLowerCase();
      }
    }
    // Pure-Dart streaming SHA-256 fallback (Windows and minimal Linux containers).
    final sink = Sha256().newHashSink();
    await for (final chunk in File(path).openRead()) {
      sink.add(chunk);
    }
    sink.close();
    final hash = await sink.hash();
    return [for (final b in hash.bytes) b.toRadixString(16).padLeft(2, '0')].join();
  }

  /// Converts [input] to [format] (e.g. `png`, `jpeg`) at [output], optionally fitting within
  /// [maxDimension] pixels on its longest side.
  static Future<({bool ok, String error})> convertImage(
    String input,
    String output, {
    required String format,
    int? maxDimension,
  }) async {
    if (Platform.isMacOS) {
      final args = [
        '-s',
        'format',
        format,
        if (maxDimension != null) ...['-Z', '$maxDimension'],
        input,
        '--out',
        output,
      ];
      final r = await Process.run('/usr/bin/sips', args);
      if (r.exitCode == 0 && File(output).existsSync()) return (ok: true, error: '');
      return (ok: false, error: '${r.stderr}'.trim());
    }
    final pathEnv = pathValue(Platform.environment);
    final resize = maxDimension == null ? const <String>[] : ['-resize', '${maxDimension}x$maxDimension>'];
    final vf = maxDimension == null
        ? const <String>[]
        : ['-vf', 'scale=min($maxDimension\\,iw):min($maxDimension\\,ih):force_original_aspect_ratio=decrease'];
    for (final (cmd, args) in [
      ('magick', [input, ...resize, output]),
      ('convert', [input, ...resize, output]),
      ('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', '-i', input, ...vf, '-frames:v', '1', output]),
    ]) {
      final exe = findExecutable(cmd, pathEnv);
      if (exe == null) continue;
      final r = await Process.run(exe, args);
      if (r.exitCode == 0 && File(output).existsSync()) return (ok: true, error: '');
    }
    return (ok: false, error: 'no image converter found (install ImageMagick or ffmpeg)');
  }

  /// Extracts a `.tar.bz2` archive at [archivePath] into [destDir].
  static Future<ProcessResult> extractTarBz2(String archivePath, String destDir) {
    if (Platform.isMacOS) {
      return Process.run('/usr/bin/tar', ['xjf', archivePath, '-C', destDir]);
    }
    return Process.run('tar', ['xjf', archivePath, '-C', destDir]);
  }
}
