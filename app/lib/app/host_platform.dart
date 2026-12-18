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

  /// Separator between directories in `PATH` (`;` on Windows, `:` on POSIX).
  static String pathListSeparator([HostOs? os]) => (os ?? currentOs) == HostOs.windows ? ';' : ':';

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
      final path = e['Path'] ?? e['PATH'] ?? '';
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
      env.removeWhere((k, _) => k.startsWith('CLAUDE') || k == 'CLAUDECODE');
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

  /// Applies POSIX `chmod` to [paths] (no-op returning true on Windows where ACLs are inherited).
  static Future<bool> chmod(String mode, List<String> paths, {bool recursive = false}) async {
    if (!isPosix() || paths.isEmpty) return true;
    final args = <String>[if (recursive) '-R', mode, ...paths];
    final r = await Process.run(_posixBin('chmod'), args);
    return r.exitCode == 0;
  }

  /// Applies POSIX `chmod` strictly (throws [onError] on non-zero exit); no-op on Windows.
  static Future<void> chmodStrict(
    String mode,
    String path, {
    required Exception Function(String stderr) onError,
  }) async {
    if (!isPosix()) return;
    final r = await Process.run(_posixBin('chmod'), [mode, path]);
    if (r.exitCode != 0) throw onError('${r.stderr}'.trim());
  }

  /// Sets mode 0600 on [path] on POSIX hosts; no-op on Windows.
  static Future<bool> restrictFile(String path) => chmod('600', [path]);

  /// Sets mode 0700 on [paths] on POSIX hosts; no-op on Windows.
  static Future<bool> restrictDirs(List<String> paths) => chmod('700', paths);

  /// Removes group and other permissions recursively under [dir] on POSIX hosts; no-op on Windows.
  static Future<ProcessResult?> tightenTree(String dir) async {
    if (!isPosix()) return null;
    return Process.run(_posixBin('chmod'), ['-R', 'go-rwx', dir]);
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
    final path = Platform.environment['PATH'] ?? '';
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
      final exe = findExecutable('sha256sum', Platform.environment['PATH'] ?? '');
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

  /// Extracts a `.tar.bz2` archive at [archivePath] into [destDir].
  static Future<ProcessResult> extractTarBz2(String archivePath, String destDir) {
    if (Platform.isMacOS) {
      return Process.run('/usr/bin/tar', ['xjf', archivePath, '-C', destDir]);
    }
    return Process.run('tar', ['xjf', archivePath, '-C', destDir]);
  }
}
