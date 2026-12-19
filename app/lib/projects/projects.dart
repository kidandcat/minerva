import 'dart:io';

import '../app/host_platform.dart';

/// Projects: plain folders under `<data>/projects`, each with a README.md that says what it is
/// (its notes and files sit next to it). The brain reads and writes them with the file tools;
/// only the index goes in its system prompt, and a worker started on a project runs inside the
/// folder with its main doc as context.
class Projects {
  Projects(this.dir, {String? home}) : home = home ?? HostPlatform.homeDir();

  final String dir;
  final String home;

  /// The doc a folder is described by: the first of these that exists.
  static const mainDocs = ['README.md', 'AGENTS.md', 'CLAUDE.md'];

  /// How much of a main doc a worker gets in its prompt.
  static const docLimit = 20000;

  static String _norm(String p) => p.replaceAll(r'\', '/').replaceFirst(RegExp(r'/+$'), '');

  /// Projects with a main doc, sorted by name, each with the first line of its doc.
  List<({String name, String summary})> list() {
    final d = Directory(dir);
    if (!d.existsSync()) return const [];
    final out = <({String name, String summary})>[];
    for (final e in d.listSync().whereType<Directory>()) {
      final doc = mainDoc(e.path);
      if (doc == null) continue;
      out.add((name: e.uri.pathSegments.where((s) => s.isNotEmpty).last, summary: _summary(doc.text)));
    }
    out.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  /// The first line of text that is not a heading (else the first heading), short.
  static String _summary(String text) {
    final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty && l != '---');
    final line = lines.firstWhere((l) => !l.startsWith('#'),
        orElse: () => lines.isEmpty ? '' : lines.first.replaceFirst(RegExp(r'^#+\s*'), ''));
    return line.length > 120 ? '${line.substring(0, 119)}…' : line;
  }

  /// The canonical name of the project [cwd] belongs to (its folder or a subfolder inside it),
  /// or null when [cwd] is not inside a known project folder.
  String? projectName(String? cwd) {
    if (cwd == null) return null;
    final cleanDir = _norm(dir);
    final clean = _norm(cwd.trim());
    if (!clean.startsWith('$cleanDir/')) return null;
    final rest = clean.substring(cleanDir.length + 1);
    if (rest.isEmpty) return null;
    final slash = rest.indexOf('/');
    final seg = (slash < 0 ? rest : rest.substring(0, slash)).toLowerCase();
    for (final p in list()) {
      if (p.name.toLowerCase() == seg) return p.name;
    }
    return null;
  }

  /// The folder of [project]: a project's name (any case), or a path (`~/…`, absolute) to any
  /// folder. Null when there is no such folder.
  String? resolve(String project) {
    final p = project.trim();
    if (p.isEmpty) return null;
    if (p == '~' || p.startsWith('~/') || p.startsWith(r'~\') || HostPlatform.isAbsolutePath(p)) {
      final path = HostPlatform.resolvePath(p, home: home);
      return Directory(path).existsSync() ? path.replaceFirst(RegExp(r'[/\\]+$'), '') : null;
    }
    // The folder's own spelling (the Mac's disk ignores case, so an exists check alone would not).
    for (final e in list()) {
      if (e.name.toLowerCase() == p.toLowerCase()) return '$dir/${e.name}';
    }
    return Directory('$dir/$p').existsSync() ? '$dir/$p' : null;
  }

  /// How the folder at [path] is named to the user: a project's name, else its path from `~`.
  String label(String path) {
    final normDir = _norm(dir);
    final normHome = _norm(home);
    final normPath = _norm(path);
    if (normPath.startsWith('$normDir/')) return normPath.substring(normDir.length + 1);
    if (normPath == normHome) return '~';
    return normPath.startsWith('$normHome/') ? '~/${normPath.substring(normHome.length + 1)}' : path;
  }

  /// The main doc of the folder at [path], or null when it has none.
  static ({String name, String text})? mainDoc(String path) {
    for (final name in mainDocs) {
      final f = File('$path/$name');
      if (f.existsSync()) return (name: name, text: f.readAsStringSync());
    }
    return null;
  }

  /// When the folder at [path] last changed: itself or the latest of the files and folders
  /// right in it (not deeper, to stay cheap).
  static DateTime modified(String path) {
    final d = Directory(path);
    var latest = d.statSync().modified;
    try {
      for (final e in d.listSync(followLinks: false)) {
        final m = e.statSync().modified;
        if (m.isAfter(latest)) latest = m;
      }
    } on FileSystemException {
      // Unreadable: the folder's own time.
    }
    return latest;
  }

  /// The projects index as a system-prompt section.
  String promptSection({Map<String, String> statuses = const {}}) {
    final projects = list();
    return [
      'Projects: folders in $dir, each with a README.md that says what it is, next to its notes and files. '
          'To create one, write $dir/<name>/README.md and set a fitting icon with project_status. When the user '
          'turns to a project, read its README.md; read and update its files with the file tools; start_worker '
          'with project runs a worker inside it; project_status updates the status, stats and icon shown on its card; '
          'project_view (or show with project) leaves interactive show views/reports waiting on a project card '
          '(only for genuine open decisions or complex results; always end them with a `buttons` node of '
          'concrete next-step actions; dismiss resolved ones via list/dismiss); '
          'todo manages generic on-screen to-dos.',
      for (final p in projects) _promptLine(p, statuses[p.name.toLowerCase()] ?? statuses[p.name]),
    ].join('\n');
  }

  static String _promptLine(({String name, String summary}) p, String? status) {
    final st = status?.trim();
    final extra = st != null && st.isNotEmpty && st != p.summary ? ' — $st' : '';
    return '- ${p.name}: ${p.summary}$extra';
  }

  /// What a worker started in the folder at [path] is told about it.
  String workerSection(String path) {
    final doc = mainDoc(path);
    var text = doc?.text.trim() ?? '';
    if (text.length > docLimit) text = '${text.substring(0, docLimit)}\n[… cut; read the rest from the file]';
    return [
      'Project: your working folder is $path.',
      if (doc != null) 'Its ${doc.name}:\n<project_doc>\n$text\n</project_doc>',
      if (_norm(path).startsWith('${_norm(dir)}/'))
        'Keep the project\'s docs there up to date with what you learn, decide or change. '
        'Use project_view only for genuine open decisions or complex results—always end its body with a `buttons` node offering '
        'concrete actions the user can tap to decide or launch the next step—and check project_view (list) before finishing to dismiss any resolved or obsolete views.',
    ].join('\n');
  }
}
