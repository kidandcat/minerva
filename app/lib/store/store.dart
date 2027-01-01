import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

/// Minerva's own local database (SQLite with FTS5): conversation history, memories, workers and
/// routines. It belongs to Minerva, not to the brain, so every brain provider shares it.
class Store {
  Store._(this.db, this.dir);

  final Database db;

  /// The app's data directory (database, skills, brain work dirs).
  final String dir;

  static Future<Store> open(String dir) async {
    await Directory(dir).create(recursive: true);
    final db = sqlite3.open('$dir/minerva.db');
    // Deleted rows (a moved secret, a forgotten memory) are overwritten, not left in free pages.
    db.execute('PRAGMA secure_delete = ON');
    final s = Store._(db, dir);
    s._migrate();
    return s;
  }

  /// In-memory store for tests.
  static Store memory(String dir) {
    final s = Store._(sqlite3.openInMemory(), dir);
    s._migrate();
    return s;
  }

  final _proactiveChanges = StreamController<List<ProactiveProposal>>.broadcast();

  /// Emits the latest pending proactive proposals whenever the table changes.
  Stream<List<ProactiveProposal>> get proactiveProposalsChanges => _proactiveChanges.stream;

  void _notifyProactiveProposals() {
    if (!_proactiveChanges.isClosed && _proactiveChanges.hasListener) {
      _proactiveChanges.add(listPendingProactiveProposals());
    }
  }

  void close() {
    if (!_proactiveChanges.isClosed) unawaited(_proactiveChanges.close());
    db.close();
  }

  void _migrate() {
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA foreign_keys = ON');
    db.execute('PRAGMA busy_timeout = 3000');
    final version = db.select('PRAGMA user_version').first.values.first as int;
    if (version < 1) {
      db.execute('''
        CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL);

        CREATE TABLE messages (
          id INTEGER PRIMARY KEY,
          ts INTEGER NOT NULL,
          role TEXT NOT NULL,
          text TEXT NOT NULL
        );
        CREATE VIRTUAL TABLE messages_fts USING fts5(text, content='messages', content_rowid='id',
          tokenize='unicode61 remove_diacritics 2');
        CREATE TRIGGER messages_ai AFTER INSERT ON messages BEGIN
          INSERT INTO messages_fts(rowid, text) VALUES (new.id, new.text);
        END;

        CREATE TABLE memories (
          id INTEGER PRIMARY KEY,
          text TEXT NOT NULL,
          essential INTEGER NOT NULL DEFAULT 0,
          created INTEGER NOT NULL,
          updated INTEGER NOT NULL
        );
        CREATE VIRTUAL TABLE memories_fts USING fts5(text, content='memories', content_rowid='id',
          tokenize='unicode61 remove_diacritics 2');
        CREATE TRIGGER memories_ai AFTER INSERT ON memories BEGIN
          INSERT INTO memories_fts(rowid, text) VALUES (new.id, new.text);
        END;
        CREATE TRIGGER memories_ad AFTER DELETE ON memories BEGIN
          INSERT INTO memories_fts(memories_fts, rowid, text) VALUES ('delete', old.id, old.text);
        END;
        CREATE TRIGGER memories_au AFTER UPDATE ON memories BEGIN
          INSERT INTO memories_fts(memories_fts, rowid, text) VALUES ('delete', old.id, old.text);
          INSERT INTO memories_fts(rowid, text) VALUES (new.id, new.text);
        END;

        CREATE TABLE workers (
          id INTEGER PRIMARY KEY,
          title TEXT NOT NULL,
          task TEXT NOT NULL,
          status TEXT NOT NULL,
          session_id TEXT NOT NULL,
          started INTEGER NOT NULL,
          finished INTEGER,
          result TEXT,
          progress TEXT
        );

        CREATE TABLE routines (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL,
          prompt TEXT NOT NULL,
          schedule TEXT NOT NULL,
          enabled INTEGER NOT NULL DEFAULT 1,
          next_run INTEGER,
          last_run INTEGER,
          created INTEGER NOT NULL
        );

        PRAGMA user_version = 1;
      ''');
    }
    if (version < 2) {
      // The folder a worker runs in (null: the workers' own), to resume it there.
      db.execute('''
        ALTER TABLE workers ADD COLUMN cwd TEXT;
        PRAGMA user_version = 2;
      ''');
    }
    if (version < 3) {
      // The model a worker runs on, as the workers panel shows it.
      db.execute('''
        ALTER TABLE workers ADD COLUMN model TEXT;
        PRAGMA user_version = 3;
      ''');
    }
    if (version < 4) {
      // The model the assistant asked a worker to run on (a ModelChoice's JSON; null: the
      // workers' model in settings), to resume it on that model.
      db.execute('''
        ALTER TABLE workers ADD COLUMN choice TEXT;
        PRAGMA user_version = 4;
      ''');
    }
    if (version < 5) {
      // Every routine run: due (its scheduled time; of missed ones, the latest), at (when it ran, was
      // found missed, or was run late or skipped), status (ran, missed, skipped), missed (how many
      // scheduled runs it stands for when they were missed, else 0) and the brain's note.
      db.execute('''
        CREATE TABLE routine_runs (
          id INTEGER PRIMARY KEY,
          routine_id INTEGER NOT NULL REFERENCES routines(id) ON DELETE CASCADE,
          due INTEGER NOT NULL,
          at INTEGER NOT NULL,
          status TEXT NOT NULL,
          missed INTEGER NOT NULL DEFAULT 0,
          result TEXT
        );
        CREATE INDEX routine_runs_routine ON routine_runs(routine_id, id);
        PRAGMA user_version = 5;
      ''');
    }
    if (version < 6) {
      // The project a routine runs in as a worker (a folder name under projects; null: it goes to
      // the brain), and what started a worker when it was not the assistant (a routine's run).
      db.execute('''
        ALTER TABLE routines ADD COLUMN project TEXT;
        ALTER TABLE workers ADD COLUMN origin TEXT;
        PRAGMA user_version = 6;
      ''');
    }
    if (version < 7) {
      // The level of the speaker who asked for a routine by voice, when it was below 3 (its runs
      // are that level too); null: the owner's.
      db.execute('''
        ALTER TABLE routines ADD COLUMN level INTEGER;
        PRAGMA user_version = 7;
      ''');
    }
    if (version < 8) {
      // What kind of worker it is: 'computer' for a computer-use worker (the Mac's and the phone's
      // screens, on the computer-use model); null: a plain background worker.
      db.execute('''
        ALTER TABLE workers ADD COLUMN kind TEXT;
        PRAGMA user_version = 8;
      ''');
    }
    if (version < 9) {
      // One-line status per project shown on the idle board (updated when a project worker ends,
      // or by the brain with project_status).
      db.execute('''
        CREATE TABLE project_status (
          project TEXT PRIMARY KEY COLLATE NOCASE,
          status TEXT NOT NULL,
          updated INTEGER NOT NULL
        );
        PRAGMA user_version = 9;
      ''');
    }
    if (version < 10) {
      // Optional local zsh command run before waking the LLM for a routine (null: none).
      db.execute('''
        ALTER TABLE routines ADD COLUMN check_script TEXT;
        PRAGMA user_version = 10;
      ''');
    }
    if (version < 11) {
      // Optional short icon name from the curated catalog shown on a project card (null: default folder).
      final cols = db.select('PRAGMA table_info(project_status)').map((r) => r['name']).toSet();
      if (!cols.contains('icon')) {
        db.execute('ALTER TABLE project_status ADD COLUMN icon TEXT');
      }
      db.execute('PRAGMA user_version = 11');
    }
    if (version < 12) {
      // Optional compact stats line (users/sales/version) shown on the collapsed project card,
      // independent from the latest worker/activity status shown when expanded.
      final cols = db.select('PRAGMA table_info(project_status)').map((r) => r['name']).toSet();
      if (!cols.contains('stats')) {
        db.execute('ALTER TABLE project_status ADD COLUMN stats TEXT');
      }
      db.execute('PRAGMA user_version = 12');
    }
    if (version < 13) {
      // On-screen to-do items, generic (project == '') or scoped to a project (case-insensitive).
      db.execute('''
        CREATE TABLE IF NOT EXISTS todos (
          id INTEGER PRIMARY KEY,
          project TEXT NOT NULL DEFAULT '' COLLATE NOCASE,
          text TEXT NOT NULL,
          done INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL,
          done_at INTEGER
        );
        CREATE INDEX IF NOT EXISTS todos_project_done ON todos(project, done, id);
        PRAGMA user_version = 13;
      ''');
    }
    if (version < 14) {
      // Proactive Telegram task proposals with inline launch button tracking.
      db.execute('''
        CREATE TABLE IF NOT EXISTS proactive_proposals (
          id INTEGER PRIMARY KEY,
          title TEXT NOT NULL,
          project TEXT NOT NULL DEFAULT '',
          why TEXT NOT NULL,
          prompt TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          telegram_message_id INTEGER,
          worker_id INTEGER,
          created_at INTEGER NOT NULL,
          launched_at INTEGER
        );
        CREATE INDEX IF NOT EXISTS proactive_proposals_status ON proactive_proposals(status, id);
        PRAGMA user_version = 14;
      ''');
    }
    if (version < 15) {
      // Pending interactive `show` views/reports attached to project cards waiting for the user.
      db.execute('''
        CREATE TABLE IF NOT EXISTS project_views (
          id INTEGER PRIMARY KEY,
          project TEXT NOT NULL COLLATE NOCASE,
          title TEXT NOT NULL,
          summary TEXT NOT NULL DEFAULT '',
          view_json TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'pending',
          created_at INTEGER NOT NULL,
          dismissed_at INTEGER
        );
        CREATE INDEX IF NOT EXISTS project_views_project_status ON project_views(project, status, id);
        PRAGMA user_version = 15;
      ''');
    }
    if (version < 16) {
      // People/contacts directory with JSON arrays for emails and phones.
      db.execute('''
        CREATE TABLE IF NOT EXISTS contacts (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL COLLATE NOCASE,
          description TEXT NOT NULL DEFAULT '',
          emails TEXT NOT NULL DEFAULT '[]',
          phones TEXT NOT NULL DEFAULT '[]',
          address TEXT NOT NULL DEFAULT '',
          language TEXT NOT NULL DEFAULT '',
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS contacts_name ON contacts(name);
        PRAGMA user_version = 16;
      ''');
    }
    if (version < 17) {
      // Persistent locks for in-flight jobs (workers, routine runs, main brain turns, pending
      // Telegram messages and webhook notices) plus restart auto-resume history for loop capping.
      db.execute('''
        CREATE TABLE IF NOT EXISTS job_locks (
          job_type TEXT NOT NULL,
          job_id TEXT NOT NULL,
          instance_id TEXT NOT NULL,
          owner_pid INTEGER NOT NULL,
          owner_start TEXT NOT NULL,
          child_pid INTEGER,
          child_start TEXT,
          started_at INTEGER NOT NULL,
          meta TEXT,
          PRIMARY KEY (job_type, job_id)
        );
        CREATE INDEX IF NOT EXISTS job_locks_instance ON job_locks(instance_id);

        CREATE TABLE IF NOT EXISTS worker_resumes (
          id INTEGER PRIMARY KEY,
          worker_id INTEGER NOT NULL REFERENCES workers(id) ON DELETE CASCADE,
          at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS worker_resumes_worker_at ON worker_resumes(worker_id, at);
        PRAGMA user_version = 17;
      ''');
    }
  }

  static int now() => DateTime.now().millisecondsSinceEpoch;

  // ------------------------------------------------------------------ kv

  String? get(String key) {
    final r = db.select('SELECT value FROM kv WHERE key = ?', [key]);
    return r.isEmpty ? null : r.first['value'] as String;
  }

  void set(String key, String? value) {
    if (value == null) {
      db.execute('DELETE FROM kv WHERE key = ?', [key]);
    } else {
      db.execute('INSERT INTO kv(key, value) VALUES (?, ?) '
          'ON CONFLICT(key) DO UPDATE SET value = excluded.value', [key, value]);
    }
  }

  // ------------------------------------------------------------------ project_status

  /// Every saved project status, keyed by lowercase project name.
  Map<String, ({String status, DateTime updated})> projectStatuses() {
    final rows = db.select("SELECT project, status, updated FROM project_status WHERE status != ''");
    return {
      for (final r in rows)
        (r['project'] as String).toLowerCase(): (
          status: r['status'] as String,
          updated: DateTime.fromMillisecondsSinceEpoch(r['updated'] as int),
        ),
    };
  }

  /// The saved status of [project] (case-insensitive), or null when none is saved.
  String? projectStatus(String project) {
    final r = db.select('SELECT status FROM project_status WHERE project = ?', [project.trim()]);
    if (r.isEmpty) return null;
    final s = (r.first['status'] as String).trim();
    return s.isEmpty ? null : s;
  }

  /// Saves [status] as [project]'s status (preserving any saved stats and icon), or clears [status]
  /// when [status] is null or empty (removing the row only when neither stats nor icon are saved).
  void setProjectStatus(String project, String? status, {int? updated}) {
    final p = project.trim();
    if (p.isEmpty) return;
    final t = status?.trim();
    if (t == null || t.isEmpty) {
      db.execute(
        "UPDATE project_status SET status = '', updated = 0 WHERE project = ? "
        "AND ((icon IS NOT NULL AND icon != '') OR (stats IS NOT NULL AND stats != ''))",
        [p],
      );
      db.execute(
        "DELETE FROM project_status WHERE project = ? "
        "AND (icon IS NULL OR icon = '') AND (stats IS NULL OR stats = '')",
        [p],
      );
    } else {
      db.execute(
        'INSERT INTO project_status(project, status, updated) VALUES (?, ?, ?) '
        'ON CONFLICT(project) DO UPDATE SET project = excluded.project, status = excluded.status, '
        'updated = excluded.updated',
        [p, t, updated ?? now()],
      );
    }
  }

  /// Every saved project stats line, keyed by lowercase project name.
  Map<String, String> projectStats() {
    final rows = db.select("SELECT project, stats FROM project_status WHERE stats IS NOT NULL AND stats != ''");
    return {
      for (final r in rows) (r['project'] as String).toLowerCase(): r['stats'] as String,
    };
  }

  /// The saved stats line of [project] (case-insensitive), or null when none is saved.
  String? projectStatsFor(String project) {
    final r = db.select('SELECT stats FROM project_status WHERE project = ?', [project.trim()]);
    if (r.isEmpty) return null;
    final s = (r.first['stats'] as String?)?.trim();
    return s == null || s.isEmpty ? null : s;
  }

  /// Saves [stats] for [project] (preserving any saved status, timestamp and icon), or clears
  /// [stats] when [stats] is null or empty (removing the row only when no status or icon is saved).
  void setProjectStats(String project, String? stats) {
    final p = project.trim();
    if (p.isEmpty) return;
    final t = stats?.trim();
    if (t == null || t.isEmpty) {
      db.execute(
        "UPDATE project_status SET stats = NULL WHERE project = ? "
        "AND (status != '' OR (icon IS NOT NULL AND icon != ''))",
        [p],
      );
      db.execute(
        "DELETE FROM project_status WHERE project = ? "
        "AND status = '' AND (icon IS NULL OR icon = '')",
        [p],
      );
    } else {
      db.execute(
        "INSERT INTO project_status(project, status, updated, stats) VALUES (?, '', 0, ?) "
        'ON CONFLICT(project) DO UPDATE SET project = excluded.project, stats = excluded.stats',
        [p, t],
      );
    }
  }

  /// Every saved project icon name, keyed by lowercase project name.
  Map<String, String> projectIcons() {
    final rows = db.select("SELECT project, icon FROM project_status WHERE icon IS NOT NULL AND icon != ''");
    return {
      for (final r in rows) (r['project'] as String).toLowerCase(): r['icon'] as String,
    };
  }

  /// The saved icon name of [project] (case-insensitive), or null when using the default folder icon.
  String? projectIcon(String project) {
    final r = db.select('SELECT icon FROM project_status WHERE project = ?', [project.trim()]);
    if (r.isEmpty) return null;
    final icon = (r.first['icon'] as String?)?.trim();
    return icon == null || icon.isEmpty ? null : icon;
  }

  /// Saves [icon] for [project] (preserving any saved status, timestamp and stats), or resets to
  /// default folder when [icon] is null, empty, or `'folder'` (removing the row only when no
  /// status or stats are saved).
  void setProjectIcon(String project, String? icon) {
    final p = project.trim();
    if (p.isEmpty) return;
    final v = icon?.trim().toLowerCase();
    if (v == null || v.isEmpty || v == 'folder') {
      db.execute(
        "UPDATE project_status SET icon = NULL WHERE project = ? "
        "AND (status != '' OR (stats IS NOT NULL AND stats != ''))",
        [p],
      );
      db.execute(
        "DELETE FROM project_status WHERE project = ? "
        "AND status = '' AND (stats IS NULL OR stats = '')",
        [p],
      );
    } else {
      db.execute(
        "INSERT INTO project_status(project, status, updated, icon) VALUES (?, '', 0, ?) "
        'ON CONFLICT(project) DO UPDATE SET project = excluded.project, icon = excluded.icon',
        [p, v],
      );
    }
  }

  // ------------------------------------------------------------------ history

  void addMessage(String role, String text, {int? ts}) {
    final t = text.trim();
    if (t.isEmpty) return;
    db.execute('INSERT INTO messages(ts, role, text) VALUES (?, ?, ?)', [ts ?? now(), role, t]);
  }

  /// Full-text search (newest first), or the latest messages when [query] is empty.
  List<Row> searchMessages(String query, {int limit = 10, int? before}) {
    final q = ftsQuery(query);
    if (q.isEmpty) {
      return db.select(
        'SELECT id, ts, role, text FROM messages WHERE (? IS NULL OR ts < ?) ORDER BY id DESC LIMIT ?',
        [before, before, limit],
      );
    }
    return db.select(
      'SELECT m.id, m.ts, m.role, snippet(messages_fts, 0, '
      "'«', '»', '…', 40) AS text FROM messages_fts JOIN messages m ON m.id = messages_fts.rowid "
      'WHERE messages_fts MATCH ? AND (? IS NULL OR m.ts < ?) ORDER BY rank LIMIT ?',
      [q, before, before, limit],
    );
  }

  /// Messages around [id] (for context after a search hit).
  List<Row> messagesAround(int id, {int span = 4}) => db.select(
        'SELECT id, ts, role, text FROM messages WHERE id BETWEEN ? AND ? ORDER BY id',
        [id - span, id + span],
      );

  /// Assistant messages near [aroundMs] (within ±15 min, closest first), falling back to the
  /// newest assistant messages when none fall in that window or [aroundMs] is null.
  List<String> candidateAssistantMessages({int? aroundMs, int limit = 20}) {
    if (aroundMs != null) {
      final rows = db.select(
        "SELECT text FROM messages WHERE role = 'assistant' AND ts BETWEEN ? AND ? "
        'ORDER BY ABS(ts - ?) ASC, id DESC LIMIT ?',
        [aroundMs - 900000, aroundMs + 900000, aroundMs, limit],
      );
      if (rows.isNotEmpty) return [for (final r in rows) r['text'] as String];
    }
    final rows = db.select(
      "SELECT text FROM messages WHERE role = 'assistant' ORDER BY id DESC LIMIT ?",
      [limit],
    );
    return [for (final r in rows) r['text'] as String];
  }

  // ------------------------------------------------------------------ memories

  int addMemory(String text, {bool essential = false}) {
    final t = now();
    db.execute('INSERT INTO memories(text, essential, created, updated) VALUES (?, ?, ?, ?)',
        [text.trim(), essential ? 1 : 0, t, t]);
    return db.lastInsertRowId;
  }

  bool updateMemory(int id, {String? text, bool? essential}) {
    db.execute(
      'UPDATE memories SET text = coalesce(?, text), essential = coalesce(?, essential), updated = ? '
      'WHERE id = ?',
      [text?.trim(), essential == null ? null : (essential ? 1 : 0), now(), id],
    );
    return db.updatedRows > 0;
  }

  bool deleteMemory(int id) {
    db.execute('DELETE FROM memories WHERE id = ?', [id]);
    return db.updatedRows > 0;
  }

  List<Row> searchMemories(String query, {int limit = 20}) {
    final q = ftsQuery(query);
    if (q.isEmpty) {
      return db.select('SELECT id, text, essential, updated FROM memories ORDER BY updated DESC LIMIT ?',
          [limit]);
    }
    return db.select(
      'SELECT m.id, m.text, m.essential, m.updated FROM memories_fts JOIN memories m '
      'ON m.id = memories_fts.rowid WHERE memories_fts MATCH ? ORDER BY rank LIMIT ?',
      [q, limit],
    );
  }

  List<Row> essentialMemories() =>
      db.select('SELECT id, text FROM memories WHERE essential = 1 ORDER BY id');

  // ------------------------------------------------------------------ todos

  static TodoItem _todoFromRow(Row r) => TodoItem(
        id: r['id'] as int,
        project: r['project'] as String,
        text: r['text'] as String,
        done: (r['done'] as int) != 0,
        createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
        doneAt: r['done_at'] is int ? DateTime.fromMillisecondsSinceEpoch(r['done_at'] as int) : null,
      );

  /// Lists to-do items. When [project] is null, returns all items (generic and project-scoped);
  /// pass `''` for generic items only, or a project name (case-insensitive).
  List<TodoItem> listTodos({String? project, bool includeDone = false}) {
    final where = <String>[];
    final params = <Object?>[];
    if (project != null) {
      where.add('project = ?');
      params.add(project.trim());
    }
    if (!includeDone) {
      where.add('done = 0');
    }
    final clause = where.isEmpty ? '' : ' WHERE ${where.join(' AND ')}';
    final rows = db.select(
      'SELECT id, project, text, done, created_at, done_at FROM todos$clause ORDER BY done ASC, id ASC',
      params,
    );
    return [for (final r in rows) _todoFromRow(r)];
  }

  /// Returns the to-do with [id], or null if it does not exist.
  TodoItem? todoById(int id) {
    final rows = db.select(
      'SELECT id, project, text, done, created_at, done_at FROM todos WHERE id = ?',
      [id],
    );
    return rows.isEmpty ? null : _todoFromRow(rows.first);
  }

  /// Adds an open to-do item ([project] `''` for generic) and returns its id.
  int addTodo(String text, {String project = '', int? createdAt}) {
    final t = text.trim();
    if (t.isEmpty) throw ArgumentError.value(text, 'text', 'todo text cannot be empty');
    db.execute(
      'INSERT INTO todos(project, text, done, created_at, done_at) VALUES (?, ?, 0, ?, NULL)',
      [project.trim(), t, createdAt ?? now()],
    );
    return db.lastInsertRowId;
  }

  /// Marks to-do [id] as [done] (default true; false reopens it). Returns false if [id] is missing.
  bool setTodoDone(int id, {bool done = true, int? doneAt}) {
    db.execute(
      'UPDATE todos SET done = ?, done_at = ? WHERE id = ?',
      [done ? 1 : 0, done ? (doneAt ?? now()) : null, id],
    );
    return db.updatedRows > 0;
  }

  /// Deletes to-do [id]. Returns false if [id] is missing.
  bool deleteTodo(int id) {
    db.execute('DELETE FROM todos WHERE id = ?', [id]);
    return db.updatedRows > 0;
  }

  /// Open to-do counts keyed by lowercase project name (`''` for generic to-dos).
  Map<String, int> openTodoCountsByProject() {
    final rows = db.select(
      'SELECT LOWER(project) AS p, COUNT(*) AS n FROM todos WHERE done = 0 GROUP BY LOWER(project)',
    );
    return {
      for (final r in rows) r['p'] as String: r['n'] as int,
    };
  }

  /// Open to-dos grouped by lowercase project name (`''` for generic to-dos), in insertion order.
  Map<String, List<TodoItem>> openTodosByProject() {
    final rows = db.select(
      'SELECT id, project, text, done, created_at, done_at FROM todos WHERE done = 0 ORDER BY id ASC',
    );
    final out = <String, List<TodoItem>>{};
    for (final r in rows) {
      final item = _todoFromRow(r);
      (out[item.project.toLowerCase()] ??= []).add(item);
    }
    return out;
  }

  // ------------------------------------------------------------------ activity & proactive proposals

  /// Timestamp of the latest user message in history, or null when none exists.
  DateTime? lastUserMessageAt() {
    final rows = db.select("SELECT MAX(ts) AS ts FROM messages WHERE role = 'user'");
    final ts = rows.isEmpty ? null : rows.first['ts'] as int?;
    return ts == null ? null : DateTime.fromMillisecondsSinceEpoch(ts);
  }

  /// Timestamp of the latest finished worker, or null when no worker has finished yet.
  DateTime? lastWorkerFinishedAt() {
    final rows = db.select('SELECT MAX(finished) AS ts FROM workers WHERE finished IS NOT NULL');
    final ts = rows.isEmpty ? null : rows.first['ts'] as int?;
    return ts == null ? null : DateTime.fromMillisecondsSinceEpoch(ts);
  }

  static ProactiveProposal _proposalFromRow(Row r) => ProactiveProposal(
        id: r['id'] as int,
        title: r['title'] as String,
        project: r['project'] as String,
        why: r['why'] as String,
        prompt: r['prompt'] as String,
        status: r['status'] as String,
        telegramMessageId: r['telegram_message_id'] as int?,
        workerId: r['worker_id'] as int?,
        createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
        launchedAt: r['launched_at'] is int ? DateTime.fromMillisecondsSinceEpoch(r['launched_at'] as int) : null,
      );

  /// Inserts a pending proactive proposal and returns its row id.
  int addProactiveProposal({
    required String title,
    String project = '',
    required String why,
    required String prompt,
    int? createdAt,
  }) {
    db.execute(
      "INSERT INTO proactive_proposals(title, project, why, prompt, status, created_at) VALUES (?, ?, ?, ?, 'pending', ?)",
      [title.trim(), project.trim(), why.trim(), prompt.trim(), createdAt ?? now()],
    );
    final id = db.lastInsertRowId;
    _notifyProactiveProposals();
    return id;
  }

  /// Links [telegramMessageId] to proactive proposal [id] after sending it to Telegram.
  void setProactiveProposalMessageId(int id, int telegramMessageId) {
    db.execute('UPDATE proactive_proposals SET telegram_message_id = ? WHERE id = ?', [telegramMessageId, id]);
    if (db.updatedRows > 0) _notifyProactiveProposals();
  }

  /// Returns proactive proposal [id], or null if missing.
  ProactiveProposal? proactiveProposalById(int id) {
    final rows = db.select(
      'SELECT id, title, project, why, prompt, status, telegram_message_id, worker_id, created_at, launched_at '
      'FROM proactive_proposals WHERE id = ?',
      [id],
    );
    return rows.isEmpty ? null : _proposalFromRow(rows.first);
  }

  /// Returns the latest proactive proposal linked to [telegramMessageId], or null if none.
  ProactiveProposal? proactiveProposalByTelegramMessageId(int telegramMessageId) {
    final rows = db.select(
      'SELECT id, title, project, why, prompt, status, telegram_message_id, worker_id, created_at, launched_at '
      'FROM proactive_proposals WHERE telegram_message_id = ? ORDER BY id DESC LIMIT 1',
      [telegramMessageId],
    );
    return rows.isEmpty ? null : _proposalFromRow(rows.first);
  }

  /// Whether at least one proactive proposal is still `'pending'` in Minerva.
  bool hasPendingProactiveProposals() =>
      db.select("SELECT 1 FROM proactive_proposals WHERE status = 'pending' LIMIT 1").isNotEmpty;

  /// Pending proactive proposals ready for display, newest batch first (at most [limit]).
  List<ProactiveProposal> listPendingProactiveProposals({int limit = 4}) {
    final rows = db.select(
      'SELECT id, title, project, why, prompt, status, telegram_message_id, worker_id, created_at, launched_at '
      "FROM proactive_proposals WHERE status = 'pending' ORDER BY created_at DESC, id ASC LIMIT ?",
      [limit],
    );
    return [for (final r in rows) _proposalFromRow(r)];
  }

  /// Latest proactive proposals, newest first.
  List<ProactiveProposal> recentProactiveProposals({int limit = 20}) {
    final rows = db.select(
      'SELECT id, title, project, why, prompt, status, telegram_message_id, worker_id, created_at, launched_at '
      'FROM proactive_proposals ORDER BY id DESC LIMIT ?',
      [limit],
    );
    return [for (final r in rows) _proposalFromRow(r)];
  }

  /// Atomically transitions proposal [id] from `'pending'` to `'launching'` to prevent double launches.
  bool claimProactiveProposal(int id) {
    db.execute("UPDATE proactive_proposals SET status = 'launching' WHERE id = ? AND status = 'pending'", [id]);
    final changed = db.updatedRows > 0;
    if (changed) _notifyProactiveProposals();
    return changed;
  }

  /// Marks proposal [id] as `'launched'` with its spawned [workerId].
  void markProactiveProposalLaunched(int id, {required int workerId, int? launchedAt}) {
    db.execute(
      "UPDATE proactive_proposals SET status = 'launched', worker_id = ?, launched_at = ? WHERE id = ?",
      [workerId, launchedAt ?? now(), id],
    );
    if (db.updatedRows > 0) _notifyProactiveProposals();
  }

  /// Reverts proposal [id] from `'launching'` back to `'pending'` if worker start failed.
  void revertProactiveProposalPending(int id) {
    db.execute("UPDATE proactive_proposals SET status = 'pending' WHERE id = ? AND status = 'launching'", [id]);
    if (db.updatedRows > 0) _notifyProactiveProposals();
  }

  /// Marks pending proposal [id] as `'dismissed'` so it disappears from Minerva's UI without launching.
  bool dismissProactiveProposal(int id) {
    db.execute("UPDATE proactive_proposals SET status = 'dismissed' WHERE id = ? AND status = 'pending'", [id]);
    final changed = db.updatedRows > 0;
    if (changed) _notifyProactiveProposals();
    return changed;
  }

  // ------------------------------------------------------------------ project views

  static ProjectViewItem _projectViewFromRow(Row r) {
    Map<String, dynamic> decoded;
    try {
      final raw = jsonDecode(r['view_json'] as String);
      decoded = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
    } catch (_) {
      decoded = <String, dynamic>{};
    }
    return ProjectViewItem(
      id: r['id'] as int,
      project: r['project'] as String,
      title: r['title'] as String,
      summary: r['summary'] as String,
      view: decoded,
      status: r['status'] as String,
      createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
      dismissedAt: r['dismissed_at'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(r['dismissed_at'] as int),
    );
  }

  /// Inserts a new pending interactive `show` view/report for [project] and returns its id.
  int addProjectView({
    required String project,
    required String title,
    String summary = '',
    required Map<String, dynamic> view,
    int? createdAt,
  }) {
    db.execute(
      "INSERT INTO project_views(project, title, summary, view_json, status, created_at) "
      "VALUES (?, ?, ?, ?, 'pending', ?)",
      [project.trim(), title.trim(), summary.trim(), jsonEncode(view), createdAt ?? now()],
    );
    return db.lastInsertRowId;
  }

  /// Returns project view [id], or null if missing.
  ProjectViewItem? projectViewById(int id) {
    final rows = db.select(
      'SELECT id, project, title, summary, view_json, status, created_at, dismissed_at '
      'FROM project_views WHERE id = ?',
      [id],
    );
    return rows.isEmpty ? null : _projectViewFromRow(rows.first);
  }

  /// Lists project views, optionally filtered by [project] (case-insensitive) and [includeDismissed],
  /// newest first.
  List<ProjectViewItem> listProjectViews({String? project, bool includeDismissed = false}) {
    final where = <String>[];
    final args = <Object?>[];
    if (project != null) {
      where.add('project = ? COLLATE NOCASE');
      args.add(project.trim());
    }
    if (!includeDismissed) {
      where.add("status = 'pending'");
    }
    final clause = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')} ';
    final rows = db.select(
      'SELECT id, project, title, summary, view_json, status, created_at, dismissed_at '
      'FROM project_views ${clause}ORDER BY id DESC',
      args,
    );
    return [for (final r in rows) _projectViewFromRow(r)];
  }

  /// Pending project views grouped by lowercase project name, newest first.
  Map<String, List<ProjectViewItem>> pendingProjectViewsByProject() {
    final rows = db.select(
      'SELECT id, project, title, summary, view_json, status, created_at, dismissed_at '
      "FROM project_views WHERE status = 'pending' ORDER BY id DESC",
    );
    final out = <String, List<ProjectViewItem>>{};
    for (final r in rows) {
      final item = _projectViewFromRow(r);
      (out[item.project.toLowerCase()] ??= []).add(item);
    }
    return out;
  }

  /// Marks pending project view [id] as `'dismissed'` so it disappears from the project card.
  bool dismissProjectView(int id) {
    db.execute(
      "UPDATE project_views SET status = 'dismissed', dismissed_at = ? WHERE id = ? AND status = 'pending'",
      [now(), id],
    );
    return db.updatedRows > 0;
  }

  /// Permanently deletes project view [id].
  bool deleteProjectView(int id) {
    db.execute('DELETE FROM project_views WHERE id = ?', [id]);
    return db.updatedRows > 0;
  }

  // ------------------------------------------------------------------ contacts

  static final _phoneSepRe = RegExp(r'[\s\-().]');
  static final _nonDigitRe = RegExp(r'[^0-9]');
  static final _phoneTokenRe = RegExp(r'^[0-9+\s\-().]+$');
  static final _wsRe = RegExp(r'\s+');

  static List<String> _decodeStringList(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return List<String>.unmodifiable([
        for (final item in decoded)
          if (item is String && item.trim().isNotEmpty) item.trim(),
      ]);
    } catch (_) {
      return const [];
    }
  }

  static List<String> _cleanEmails(Iterable<String> items) {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in items) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final key = trimmed.toLowerCase();
      if (seen.add(key)) out.add(trimmed);
    }
    return out;
  }

  static List<String> _cleanPhones(Iterable<String> items) {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in items) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final key = trimmed.replaceAll(_phoneSepRe, '');
      if (key.isNotEmpty && seen.add(key)) out.add(trimmed);
    }
    return out;
  }

  static String _foldSearchText(String s) {
    final lower = s.toLowerCase();
    final out = StringBuffer();
    for (var i = 0; i < lower.length; i++) {
      final ch = lower[i];
      out.write(switch (ch) {
        'á' || 'à' || 'ä' || 'â' || 'ã' || 'å' => 'a',
        'é' || 'è' || 'ë' || 'ê' => 'e',
        'í' || 'ì' || 'ï' || 'î' => 'i',
        'ó' || 'ò' || 'ö' || 'ô' || 'õ' => 'o',
        'ú' || 'ù' || 'ü' || 'û' => 'u',
        'ñ' => 'n',
        'ç' => 'c',
        'ý' || 'ÿ' => 'y',
        _ => ch,
      });
    }
    return out.toString();
  }

  static String _digitsOnly(String s) => s.replaceAll(_nonDigitRe, '');

  static Contact _contactFromRow(Row r) => Contact(
        id: r['id'] as int,
        name: r['name'] as String,
        description: r['description'] as String,
        emails: _decodeStringList(r['emails']),
        phones: _decodeStringList(r['phones']),
        address: r['address'] as String,
        language: r['language'] as String,
        createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
      );

  /// Inserts a contact into the directory and returns its row id.
  int addContact({
    required String name,
    String description = '',
    List<String> emails = const [],
    List<String> phones = const [],
    String address = '',
    String language = '',
    int? createdAt,
  }) {
    final cleanName = name.trim();
    if (cleanName.isEmpty) throw ArgumentError.value(name, 'name', 'contact name cannot be empty');
    final t = createdAt ?? now();
    db.execute(
      'INSERT INTO contacts(name, description, emails, phones, address, language, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [
        cleanName,
        description.trim(),
        jsonEncode(_cleanEmails(emails)),
        jsonEncode(_cleanPhones(phones)),
        address.trim(),
        language.trim().toLowerCase(),
        t,
        t,
      ],
    );
    return db.lastInsertRowId;
  }

  /// Returns the contact with [id], or null if missing.
  Contact? contactById(int id) {
    final rows = db.select(
      'SELECT id, name, description, emails, phones, address, language, created_at, updated_at '
      'FROM contacts WHERE id = ?',
      [id],
    );
    return rows.isEmpty ? null : _contactFromRow(rows.first);
  }

  /// Lists contacts sorted alphabetically by name (case-insensitive), optionally capped at [limit].
  List<Contact> listContacts({int? limit}) {
    final sql = 'SELECT id, name, description, emails, phones, address, language, created_at, updated_at '
        'FROM contacts ORDER BY name COLLATE NOCASE ASC, id ASC'
        '${limit != null ? ' LIMIT ?' : ''}';
    final rows = limit != null ? db.select(sql, [limit]) : db.select(sql);
    return [for (final r in rows) _contactFromRow(r)];
  }

  /// Searches contacts across name, description, emails, phones (including digit-only match) and
  /// address, ignoring case and common Latin diacritics. Every whitespace token must match.
  List<Contact> searchContacts(String query, {int limit = 20}) {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return listContacts(limit: limit);
    final tokens = trimmed
        .split(_wsRe)
        .where((t) => t.isNotEmpty)
        .map((t) => (folded: _foldSearchText(t), digits: _phoneTokenRe.hasMatch(t) ? _digitsOnly(t) : ''))
        .toList();
    if (tokens.isEmpty) return listContacts(limit: limit);

    final all = listContacts();
    final matches = <(int score, Contact contact)>[];
    for (final c in all) {
      final fName = _foldSearchText(c.name);
      final fDesc = _foldSearchText(c.description);
      final fEmails = [for (final e in c.emails) _foldSearchText(e)];
      final fPhones = [for (final ph in c.phones) (folded: _foldSearchText(ph), digits: _digitsOnly(ph))];
      final fAddress = _foldSearchText(c.address);

      var ok = true;
      var score = 5;
      for (final tok in tokens) {
        final t = tok.folded;
        final d = tok.digits;
        int? tokScore;
        if (fName == t) {
          tokScore = 0;
        } else if (fName.startsWith(t)) {
          tokScore = 1;
        } else if (fName.contains(t)) {
          tokScore = 2;
        } else if (fEmails.any((e) => e.contains(t)) ||
            fPhones.any((ph) => ph.folded.contains(t) || (d.isNotEmpty && ph.digits.contains(d)))) {
          tokScore = 3;
        } else if (fDesc.contains(t)) {
          tokScore = 4;
        } else if (fAddress.contains(t)) {
          tokScore = 5;
        }
        if (tokScore == null) {
          ok = false;
          break;
        }
        if (tokScore < score) score = tokScore;
      }
      if (ok) matches.add((score, c));
    }

    matches.sort((a, b) {
      final byScore = a.$1.compareTo(b.$1);
      if (byScore != 0) return byScore;
      final byName = a.$2.name.toLowerCase().compareTo(b.$2.name.toLowerCase());
      if (byName != 0) return byName;
      return a.$2.id.compareTo(b.$2.id);
    });
    return [for (final m in matches.take(limit)) m.$2];
  }

  /// Updates only the provided non-null fields of contact [id]. Returns false if [id] is missing.
  bool updateContact(
    int id, {
    String? name,
    String? description,
    List<String>? emails,
    List<String>? phones,
    String? address,
    String? language,
    int? updatedAt,
  }) {
    final existing = contactById(id);
    if (existing == null) return false;
    final nextName = name == null ? existing.name : name.trim();
    if (nextName.isEmpty) throw ArgumentError.value(name, 'name', 'contact name cannot be empty');
    db.execute(
      'UPDATE contacts SET name = ?, description = ?, emails = ?, phones = ?, address = ?, '
      'language = ?, updated_at = ? WHERE id = ?',
      [
        nextName,
        description == null ? existing.description : description.trim(),
        emails == null ? jsonEncode(existing.emails) : jsonEncode(_cleanEmails(emails)),
        phones == null ? jsonEncode(existing.phones) : jsonEncode(_cleanPhones(phones)),
        address == null ? existing.address : address.trim(),
        language == null ? existing.language : language.trim().toLowerCase(),
        updatedAt ?? now(),
        id,
      ],
    );
    return db.updatedRows > 0;
  }

  /// Deletes contact [id]. Returns false if [id] is missing.
  bool deleteContact(int id) {
    db.execute('DELETE FROM contacts WHERE id = ?', [id]);
    return db.updatedRows > 0;
  }

  /// Turns free text into an FTS5 query: every word as a prefix term, joined with OR, so a
  /// spoken query ("lo del dentista") finds rows with any of its words (best ranked first).
  static String ftsQuery(String text) {
    final words = RegExp(r'[\p{L}\p{N}]+', unicode: true)
        .allMatches(text.toLowerCase())
        .map((m) => m.group(0)!)
        .where((w) => w.length > 1)
        .toSet();
    return words.map((w) => '"$w"*').join(' OR ');
  }
}

/// A persisted to-do item, generic (`project == ''`) or linked to a project.
class TodoItem {
  const TodoItem({
    required this.id,
    required this.project,
    required this.text,
    required this.done,
    required this.createdAt,
    this.doneAt,
  });

  final int id;

  /// Empty string `''` for a generic to-do; project folder name when scoped to a project.
  final String project;
  final String text;
  final bool done;
  final DateTime createdAt;
  final DateTime? doneAt;

  bool get isGeneric => project.isEmpty;
}


/// A persisted proactive task proposal shown inside Minerva.
class ProactiveProposal {
  const ProactiveProposal({
    required this.id,
    required this.title,
    required this.project,
    required this.why,
    required this.prompt,
    required this.status,
    this.telegramMessageId,
    this.workerId,
    required this.createdAt,
    this.launchedAt,
  });

  final int id;
  final String title;
  final String project;
  final String why;
  final String prompt;

  /// `'pending'`, `'launching'`, `'launched'`, or `'dismissed'`.
  final String status;
  final int? telegramMessageId;
  final int? workerId;
  final DateTime createdAt;
  final DateTime? launchedAt;

  bool get isLaunched => status == 'launched';
  bool get isPending => status == 'pending';
  bool get isDismissed => status == 'dismissed';
}

/// Programmed action attached to a button inside a [ProjectViewItem]'s `show` payload.
class ProjectViewButtonAction {
  const ProjectViewButtonAction({
    required this.label,
    this.workerTitle,
    this.workerTask,
    this.workerProject,
    this.message,
    this.dismiss,
  });

  final String label;
  final String? workerTitle;
  final String? workerTask;
  final String? workerProject;
  final String? message;

  /// Whether pressing this button should also dismiss the pending project view.
  /// Defaults to `true` for worker launches and `false` for messages unless explicitly set.
  final bool? dismiss;

  bool get launchesWorker =>
      workerTask != null && workerTask!.trim().isNotEmpty;

  bool get sendsMessage =>
      message != null && message!.trim().isNotEmpty;

  bool get dismissOnly => !launchesWorker && !sendsMessage && dismiss == true;
}

/// A persisted interactive `show` view/report attached to a project card waiting for the user.
class ProjectViewItem {
  const ProjectViewItem({
    required this.id,
    required this.project,
    required this.title,
    this.summary = '',
    required this.view,
    this.status = 'pending',
    required this.createdAt,
    this.dismissedAt,
  });

  final int id;
  final String project;
  final String title;
  final String summary;

  /// Full Minerva `show` payload (`title`, optional `subtitle`, `body` nodes including interactive
  /// `buttons` that may carry programmed worker/message/dismiss actions).
  final Map<String, dynamic> view;

  /// `'pending'` or `'dismissed'`.
  final String status;
  final DateTime createdAt;
  final DateTime? dismissedAt;

  bool get isPending => status == 'pending';
  bool get isDismissed => status == 'dismissed';

  /// Compact one-line label shown at the bottom of `ProjectCard`.
  String get label => summary.trim().isNotEmpty ? summary.trim() : title.trim();

  /// Looks up a programmed action for the button with [buttonLabel] (case-insensitive) inside
  /// [view]'s `body` nodes (`buttons` / `button` / `actions`), or returns null for plain buttons.
  ProjectViewButtonAction? buttonActionFor(String buttonLabel) {
    final target = buttonLabel.trim().toLowerCase();
    if (target.isEmpty) return null;
    final body = view['body'];
    if (body is! List) return null;
    return _findButtonAction(body, target);
  }

  static ProjectViewButtonAction? _findButtonAction(List<dynamic> nodes, String targetLower) {
    for (final raw in nodes) {
      if (raw is! Map) continue;
      final type = '${raw['type'] ?? ''}'.trim().toLowerCase();
      if (type == 'buttons' || type == 'button' || type == 'actions') {
        final items = raw['items'] ?? raw['labels'];
        if (items is List) {
          for (final it in items) {
            if (it is! Map) continue;
            final label = '${it['label'] ?? it['text'] ?? it['title'] ?? ''}'.trim();
            if (label.toLowerCase() != targetLower) continue;
            final worker = it['worker'];
            String? wTitle;
            String? wTask;
            String? wProject;
            if (worker is Map) {
              wTitle = _nonEmpty(worker['title']) ?? label;
              wTask = _nonEmpty(worker['task'] ?? worker['prompt']);
              wProject = _nonEmpty(worker['project']);
            } else if (it['task'] != null || it['prompt'] != null) {
              wTitle = _nonEmpty(it['worker_title']) ?? label;
              wTask = _nonEmpty(it['task'] ?? it['prompt']);
              wProject = _nonEmpty(it['project']);
            }
            final message = _nonEmpty(it['message'] ?? it['action_message']);
            final dismiss = it['dismiss'] is bool ? it['dismiss'] as bool : null;
            if (wTask != null || message != null || dismiss != null) {
              return ProjectViewButtonAction(
                label: label,
                workerTitle: wTitle,
                workerTask: wTask,
                workerProject: wProject,
                message: message,
                dismiss: dismiss,
              );
            }
          }
        }
      }
      final children = raw['children'];
      if (children is List) {
        final found = _findButtonAction(children, targetLower);
        if (found != null) return found;
      }
    }
    return null;
  }

  static String? _nonEmpty(Object? v) {
    if (v is! String) return null;
    final t = v.trim();
    return t.isEmpty ? null : t;
  }
}

/// A persisted person/contact entry in Minerva's local directory.
class Contact {
  const Contact({
    required this.id,
    required this.name,
    this.description = '',
    this.emails = const [],
    this.phones = const [],
    this.address = '',
    this.language = '',
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String name;
  final String description;
  final List<String> emails;
  final List<String> phones;
  final String address;
  final String language;
  final DateTime createdAt;
  final DateTime updatedAt;
}
