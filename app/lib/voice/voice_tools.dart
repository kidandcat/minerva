import '../mcp/display_mcp_server.dart';
import '../tools/history_tools.dart';
import '../tools/tool_provider.dart';
import 'voice_levels.dart';
import 'voice_profile.dart';
import 'voice_speakers.dart';

/// The owner's tool for the voices Minerva tells apart (one tool, by action): list the profiles,
/// name them, give them a level, merge two of one person, delete one, and change what levels 1
/// and 2 may do. Level 3 only ([VoiceLevels.ownerOnly]).
class VoiceTools extends ToolProvider {
  VoiceTools({required this.speakers, required this.levels, required this.owner, required this.knownTools, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final VoiceSpeakers speakers;
  final VoiceLevels levels;
  final VoiceProfile owner;

  /// Every tool name the brain has, to check level_tools' lists.
  final Set<String> Function() knownTools;
  final DateTime Function() _clock;

  static const _voice = {
    'type': 'string',
    'description': 'Number (3), name, or "last" (heard last).',
  };

  static const _names = {
    'type': 'array',
    'items': {'type': 'string'},
  };

  static const tool = McpTool(
    'voice',
    'Voice profiles of people other than the owner. action: list (number, name, level, utterances, '
        'last heard, newest first; the owner\'s; what levels 1 and 2 may use; "that voice" is usually the '
        'last), name (when the owner says whose it is; "" unnames), level (when the owner says so: 0 '
        'ignored, default; 1 talk and web search; 2 also level 2\'s tools; 3 everything), merge (two '
        'profiles of one person into into, which keeps its name and level), delete (unknown again, level '
        '0), level_tools (which tools level 1 or 2 may use, 2 has 1\'s too: tools replaces the list, '
        'add/remove edit it, reset restores the default: 1 none, 2 display, video, reminders).',
    {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['list', 'name', 'level', 'merge', 'delete', 'level_tools'],
        },
        'voice': _voice,
        'name': {'type': 'string'},
        'level': {'type': 'integer', 'minimum': 0, 'maximum': 3},
        'into': _voice,
        'tools': _names,
        'add': _names,
        'remove': _names,
        'reset': {'type': 'boolean'},
      },
      'required': ['action'],
    },
  );

  @override
  List<McpTool> get tools => const [tool];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    if (name != tool.name) return ToolResult.error('error: unknown tool $name');
    switch (args['action']) {
      case 'list':
        return ToolResult(_describe());
      case 'name':
        final p = _find(args['voice']);
        if (p == null) return _noVoice(args['voice']);
        final was = p.label;
        final error = speakers.rename(p, '${args['name'] ?? ''}');
        if (error != null) return ToolResult.error('error: $error');
        return ToolResult('ok: $was is now ${p.label} (level ${p.level})');
      case 'level':
        final p = _find(args['voice']);
        if (p == null) return _noVoice(args['voice']);
        final level = (args['level'] as num?)?.toInt();
        if (level == null || level < 0 || level > 3) return const ToolResult.error('error: level must be 0, 1, 2 or 3');
        speakers.setLevel(p, level);
        return ToolResult('ok: ${p.label} is level $level');
      case 'merge':
        final from = _find(args['voice']);
        final into = _find(args['into']);
        if (from == null) return _noVoice(args['voice']);
        if (into == null) return _noVoice(args['into']);
        if (from == into) return const ToolResult.error('error: that is the same profile');
        final label = from.label;
        speakers.merge(from, into);
        return ToolResult('ok: $label merged into ${into.label} (level ${into.level}, ${into.count} samples)');
      case 'delete':
        final p = _find(args['voice']);
        if (p == null) return _noVoice(args['voice']);
        speakers.delete(p);
        return ToolResult('ok: deleted ${p.label}');
      case 'level_tools':
        return _setLevelTools(args);
    }
    return const ToolResult.error('error: action must be list, name, level, merge, delete or level_tools');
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
      ToolResult.error('error: no voice profile "${ref ?? ''}" (voice list shows them)');

  String _describe() {
    final now = _clock();
    final phoneNote = owner.phoneSamples > 0 ? ' (phone: ${owner.phoneSamples})' : '';
    final b = StringBuffer('Owner: level 3, ${owner.ready ? 'profile of ${owner.samples} utterances$phoneNote' : 'profile not enrolled yet (${owner.samples}/${VoiceProfile.enrollSamples})'}.\n');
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
