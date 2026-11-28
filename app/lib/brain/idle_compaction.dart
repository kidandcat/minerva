import 'dart:async';

import 'brain_session.dart';

/// When to compact the conversation while nothing happens: after [idle] with no activity, once
/// the context is over [threshold] of its window. Saved in the store (`idle_compact_percent`,
/// 0 turns it off, and `idle_compact_minutes`).
class IdleCompactionSettings {
  const IdleCompactionSettings({this.threshold = 0.5, this.idle = const Duration(minutes: 5)});

  final double threshold;
  final Duration idle;

  bool get enabled => threshold > 0 && idle > Duration.zero;

  static const percentKey = 'idle_compact_percent';
  static const minutesKey = 'idle_compact_minutes';

  /// From the store's values (null or unreadable: the defaults, 50% and 5 minutes).
  factory IdleCompactionSettings.from({String? percent, String? minutes}) {
    const d = IdleCompactionSettings();
    final p = double.tryParse(percent?.trim() ?? '');
    final m = double.tryParse(minutes?.trim() ?? '');
    return IdleCompactionSettings(
      threshold: p == null || p < 0 ? d.threshold : p / 100,
      idle: m == null || m < 0 ? d.idle : Duration(milliseconds: (m * 60000).round()),
    );
  }
}

/// Compacts the brain's conversation in the quiet times rather than in the middle of a turn
/// (Claude Code's own compaction waits until the context is full, and the user waits for it).
///
/// Every [activity] (a message from the user, a worker report, routine or webhook, a turn
/// starting or ending) starts the [IdleCompactionSettings.idle] wait again. When it runs out with
/// nothing going on ([quiet]) and the context over the threshold, [compact] starts it; it is not
/// tried again until there is new activity, whatever came of it.
class IdleCompaction {
  IdleCompaction({
    required this.settings,
    required this.contextUse,
    required this.quiet,
    required this.compact,
    this.log = _noLog,
  });

  /// Read each time the wait starts, so a change applies from the next activity on.
  final IdleCompactionSettings Function() settings;
  final ContextUse? Function() contextUse;

  /// Nothing is going on: no turn, no voice, nobody speaking, nothing waiting for the brain.
  final bool Function() quiet;

  /// Starts the compaction; false when the brain can't now.
  final bool Function() compact;
  final void Function(String line) log;

  static void _noLog(String _) {}

  Timer? _timer;

  /// Something happened since the last compaction (or the start).
  bool _active = false;

  bool get waiting => _timer?.isActive ?? false;

  void activity() {
    _active = true;
    _arm();
  }

  void _arm() {
    _timer?.cancel();
    _timer = null;
    final s = settings();
    if (s.enabled) _timer = Timer(s.idle, () => _due(s));
  }

  void _due(IdleCompactionSettings s) {
    _timer = null;
    if (!_active) return;
    // Something still going on (the voice finishing, a message waiting): wait again.
    if (!quiet()) return _arm();
    final use = contextUse();
    if (use == null || use.fraction < s.threshold) return;
    _active = false;
    final minutes = s.idle.inSeconds / 60;
    if (compact()) {
      log(
        'brain: compacting the conversation after ${minutes.toStringAsFixed(minutes % 1 == 0 ? 0 : 1)} min idle, '
        'context at $use',
      );
    } else {
      log('brain: could not compact the conversation (context at $use)');
    }
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
