import 'dart:convert';

/// What a voice may make Minerva do, by level (the speaker's, from `speaker_id.dart`):
///
/// - 0: nothing; Minerva doesn't answer (unknown voices).
/// - 1: talk with Minerva and have her search the web (the brain's own web tools), never anything
///   private or any action. The tools of [defaults] for 1, none out of the box.
/// - 2: level 1 plus the tools of its own list: out of the box the display, video and reminders
///   (a reminder runs at the level of who asked for it).
/// - 3: everything (the owner; and Telegram, the phone app and the screens, which are theirs).
///
/// Levels add up: level 2 may use level 1's tools too. Levels 1 and 2 are the owner's to change
/// (the voice tool's level_tools); they are kept in the store under [key]. The voice tool is level
/// 3's alone, whatever the lists say: a speaker could raise their own level with it. So is
/// computer use: its agent acts on the owner's Mac and phone, logged in everywhere.
class VoiceLevels {
  VoiceLevels({required this.get, required this.set});

  /// The store's kv, where [key] keeps the lists.
  final String? Function(String) get;
  final void Function(String, String?) set;

  static const key = 'voice_level_tools';

  static const displayTools = {'show', 'update', 'video', 'html', 'graph', 'clear', 'get_state', 'snapshot', 'minerva_window'};

  static const defaults = <int, Set<String>>{
    1: {},
    2: {...displayTools, 'routine'},
  };

  /// Tools that never go below level 3.
  static bool ownerOnly(String tool) =>
      tool == 'voice' || tool.startsWith('voice_') || tool == 'computer_use' || tool == 'phone_call';

  /// Tools that became actions of one tool (2026-11-30), as lists saved before name them. A
  /// routine's own level keeps a level 2 speaker off the owner's routines (see Routines).
  static const _renamed = {
    'create_routine': 'routine',
    'update_routine': 'routine',
    'delete_routine': 'routine',
    'log_routine_run': 'routine',
    'webhook_create': 'webhook',
    'webhook_update': 'webhook',
    'webhook_rotate': 'webhook',
    'webhook_pause': 'webhook',
    'webhook_delete': 'webhook',
  };

  /// The tools of [level]'s own list (1 or 2), without those of the levels below.
  Set<String> own(int level) {
    try {
      final m = jsonDecode(get(key) ?? '') as Map<String, dynamic>;
      final l = m['$level'];
      if (l is List) return {for (final t in l) _renamed['$t'] ?? '$t'};
    } catch (_) {
      // Not set, or broken: the defaults.
    }
    return defaults[level] ?? const {};
  }

  /// Every tool a speaker of [level] may use (levels add up); null for level 3: all of them.
  Set<String>? tools(int level) {
    if (level >= 3) return null;
    return {for (var l = 1; l <= level; l++) ...own(l)};
  }

  bool allows(int level, String tool) {
    if (level >= 3) return true;
    if (level <= 0 || ownerOnly(tool)) return false;
    return tools(level)!.contains(tool);
  }

  /// Replaces [level]'s own list (null: back to its default).
  void setOwn(int level, Set<String>? tools) {
    Map<String, dynamic> m;
    try {
      m = jsonDecode(get(key) ?? '') as Map<String, dynamic>;
    } catch (_) {
      m = {};
    }
    if (tools == null) {
      m.remove('$level');
    } else {
      m['$level'] = (tools.toList()..sort());
    }
    set(key, m.isEmpty ? null : jsonEncode(m));
  }

  /// What the brain is told about levels, in its system prompt.
  String promptSection() {
    String list(Set<String> s) => s.isEmpty ? 'none of Minerva\'s tools' : (s.toList()..sort()).join(', ');
    return '''
## Who is speaking (voice levels)
Minerva tells voices apart. Every voice turn starts with a tag such as "[speaker: Ana, level 1, 0.78]": who spoke (owner, a name the owner gave, or "voice N" for a voice not named yet), their level, and how sure the match is (0..1; or "confirmed by fingerprint", "too short to judge"). "mixed with …" means more than one voice spoke in it: the level is the least-trusted one's. Turns without that tag come from the owner's own channels (Telegram, the phone app, the screens) or from Minerva (workers, routines, webhooks): level 3, but webhooks keep their own limits and a routine says its level when it has one.
- Level 0: never answered (Minerva ignores them before you hear them).
- Level 1: talk with them and search the web for them. Never tell them anything private (emails, messages, finances, credentials, files, calendar, contacts, memories or anything else about the owner's life) and never act for them. Tools: ${list(own(1))}.
- Level 2: level 1 plus: ${list(own(2))}. Still nothing private.
- Level 3: everything (the owner).
The code enforces it: a tool beyond the speaker's level asks the owner for their fingerprint (Touch ID, the phone's, or the PIN) and runs only if they confirm, and then this turn is level 3. So call one only when the request really needs it (never just to show an answer at level 1), and if it is refused, tell them you can't. While someone below level 3 is listening, don't read private things aloud.
Voice profiles: Minerva keeps one per voice it hears that is not the owner's, anonymous ("voice N") and level 0 until the owner says otherwise ("that voice is Ana, level 2"). The voice tool lists them (sample count and when each was last heard: the voice just heard is "last"), names them, sets their level, merges two profiles of one person and deletes one; its level_tools action changes what levels 1 and 2 may use. Only the owner (level 3) can do that.''';
  }
}
