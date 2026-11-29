import '../mcp/display_mcp_server.dart';
import '../tools/history_tools.dart';
import '../tools/tool_provider.dart';
import 'voice_levels.dart';
import 'voice_profile.dart';
import 'voice_speakers.dart';

/// The owner's tools for the voices Minerva tells apart: list the profiles, name them, give
/// them a level, merge two of one person, delete one, and change what levels 1 and 2 may do.
/// Level 3 only ([VoiceLevels.ownerOnly]).
class VoiceTools extends ToolProvider {
  VoiceTools({required this.speakers, required this.levels, required this.owner, required this.knownTools, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final VoiceSpeakers speakers;
  final VoiceLevels levels;
  final VoiceProfile owner;

  /// Every tool name the brain has, to check voice_level_tools' lists.
  final Set<String> Function() knownTools;
  final DateTime Function() _clock;

  static const _voice = {
    'type': 'string',
    'description': 'The profile: its number (3 or "voice 3"), its name, or "last" for the voice heard last.',
  };

  static const _list = McpTool(
    'voice_list',
    'List the voice profiles Minerva keeps of people other than the owner: number, name, level, how '
        'many utterances it learned from and when it was last heard (the newest first); also the '
        'owner\'s profile and what levels 1 and 2 may use. "That voice" is usually the one heard last.',
    {'type': 'object', 'properties': {}},
  );

  static const _name = McpTool(
    'voice_name',
    'Name a voice profile when the owner says whose it is ("esa voz es Olga"). Empty name: anonymous again.',
    {
      'type': 'object',
      'properties': {'voice': _voice, 'name': {'type': 'string'}},
      'required': ['voice', 'name'],
    },
  );

  static const _level = McpTool(
    'voice_level',
    'Set a voice profile\'s level when the owner says so ("nivel 2"): 0 never answered (the default), '
        '1 conversation and web search, 2 also what voice_list shows for level 2, 3 everything.',
    {
      'type': 'object',
      'properties': {
        'voice': _voice,
        'level': {'type': 'integer', 'minimum': 0, 'maximum': 3},
      },
      'required': ['voice', 'level'],
    },
  );

  static const _merge = McpTool(
    'voice_merge',
    'Merge two profiles of the same person: into keeps its name and level and learns from the other, '
        'which goes away.',
    {
      'type': 'object',
      'properties': {'voice': _voice, 'into': _voice},
      'required': ['voice', 'into'],
    },
  );

  static const _delete = McpTool(
    'voice_delete',
    'Delete a voice profile (that voice is unknown again, level 0, when it is heard next).',
    {
      'type': 'object',
      'properties': {'voice': _voice},
      'required': ['voice'],
    },
  );

  static const _levelTools = McpTool(
    'voice_level_tools',
    'Change which of Minerva\'s tools level 1 or level 2 may use (level 2 also has level 1\'s). '
        'tools replaces the level\'s list, add and remove change it, reset puts back the default '
        '(level 1: none; level 2: the display, video and reminders). The voice_* tools stay level 3.',
    {
      'type': 'object',
      'properties': {
        'level': {'type': 'integer', 'enum': [1, 2]},
        'tools': {'type': 'array', 'items': {'type': 'string'}},
        'add': {'type': 'array', 'items': {'type': 'string'}},
        'remove': {'type': 'array', 'items': {'type': 'string'}},
        'reset': {'type': 'boolean'},
      },
      'required': ['level'],
    },
  );

  @override
  List<McpTool> get tools => const [_list, _name, _level, _merge, _delete, _levelTools];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    switch (name) {
      case 'voice_list':
        return ToolResult(_describe());
      case 'voice_name':
        final p = _find(args['voice']);
        if (p == null) return _noVoice(args['voice']);
        final was = p.label;
        final error = speakers.rename(p, '${args['name'] ?? ''}');
        if (error != null) return ToolResult.error('error: $error');
        return ToolResult('ok: $was is now ${p.label} (level ${p.level})');
      case 'voice_level':
        final p = _find(args['voice']);
        if (p == null) return _noVoice(args['voice']);
        final level = (args['level'] as num?)?.toInt();
        if (level == null || level < 0 || level > 3) return const ToolResult.error('error: level must be 0, 1, 2 or 3');
        speakers.setLevel(p, level);
        return ToolResult('ok: ${p.label} is level $level');
      case 'voice_merge':
        final from = _find(args['voice']);
        final into = _find(args['into']);
        if (from == null) return _noVoice(args['voice']);
        if (into == null) return _noVoice(args['into']);
        if (from == into) return const ToolResult.error('error: that is the same profile');
        final label = from.label;
        speakers.merge(from, into);
        return ToolResult('ok: $label merged into ${into.label} (level ${into.level}, ${into.count} samples)');
      case 'voice_delete':
        final p = _find(args['voice']);
        if (p == null) return _noVoice(args['voice']);
        speakers.delete(p);
        return ToolResult('ok: deleted ${p.label}');
      case 'voice_level_tools':
        return _setLevelTools(args);
    }
    return ToolResult.error('error: unknown tool $name');
  }

  ToolResult _setLevelTools(Map<String, dynamic> args) {
    final level = (args['level'] as num?)?.toInt() ?? 0;
    if (level != 1 && level != 2) return const ToolResult.error('error: level must be 1 or 2');
    Set<String> names(Object? v) => v is List ? {for (final t in v) '$t'.trim()} : {};
    if (args['reset'] == true) {
      levels.setOwn(level, null);
    } else {
      final list = args['tools'] is List ? names(args['tools']) : levels.own(level);
      final add = names(args['add']);
      final known = knownTools();
      final bad = [
        for (final t in {...list, ...add})
          if (!known.contains(t) && !levels.own(level).contains(t)) t,
      ];
      if (bad.isNotEmpty) return ToolResult.error('error: no such tool: ${bad.join(', ')}');
      final owner = [for (final t in {...list, ...add}) if (VoiceLevels.ownerOnly(t)) t];
      if (owner.isNotEmpty) return ToolResult.error('error: ${owner.join(', ')} stay level 3');
      levels.setOwn(level, {...list, ...add}..removeAll(names(args['remove'])));
    }
    final own = levels.own(level);
    return ToolResult('ok: level $level may use ${own.isEmpty ? 'none of Minerva\'s tools' : (own.toList()..sort()).join(', ')}'
        '${level == 2 ? ' (and level 1\'s)' : ''}');
  }

  SpeakerProfile? _find(Object? ref) => ref == null ? null : speakers.find('$ref');

  ToolResult _noVoice(Object? ref) =>
      ToolResult.error('error: no voice profile "${ref ?? ''}" (voice_list shows them)');

  String _describe() {
    final now = _clock();
    final b = StringBuffer('Owner: level 3, ${owner.ready ? 'profile of ${owner.samples} utterances' : 'profile not enrolled yet (${owner.samples}/${VoiceProfile.enrollSamples})'}.\n');
    final all = speakers.all.toList()..sort((a, b) => b.lastHeard.compareTo(a.lastHeard));
    if (all.isEmpty) {
      b.writeln('No other voices yet.');
    } else {
      b.writeln('Other voices (newest first):');
      for (final p in all) {
        b.writeln('- ${p.id}: ${p.name ?? '(unnamed)'}, level ${p.level}, ${p.count} sample${p.count == 1 ? '' : 's'}, '
            'last heard ${formatStamp(p.lastHeard)} (${_ago(now.difference(p.lastHeard))}), first ${formatStamp(p.created)}');
      }
    }
    String list(Set<String> s) => s.isEmpty ? 'none of Minerva\'s tools' : (s.toList()..sort()).join(', ');
    b
      ..writeln('Level 1 (conversation and web search) may use: ${list(levels.own(1))}.')
      ..write('Level 2 may also use: ${list(levels.own(2))}.');
    return b.toString();
  }

  static String _ago(Duration d) {
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} min ago';
    if (d.inDays < 1) return '${d.inHours} h ago';
    return '${d.inDays} days ago';
  }
}
