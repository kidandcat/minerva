import 'dart:async';

import 'brain_session.dart';

/// When to compact the conversation while nothing happens: after [idle] with no activity, once
/// the context is over [threshold] of its window. Saved in the store (`idle_compact_percent`,
/// 0 turns it off, and `idle_compact_minutes`).
///
/// The default 4 minutes is under the prompt cache's 5-minute lifetime
/// ([IdleCompaction.promptCacheTtl]): `/compact` reads the whole conversation again, and with the
/// cache still warm that read is a cheap cache hit instead of a full, cold one.
class IdleCompactionSettings {
  const IdleCompactionSettings({this.threshold = 0.5, this.idle = const Duration(minutes: 4)});

  final double threshold;
  final Duration idle;

  bool get enabled => threshold > 0 && idle > Duration.zero;

  static const percentKey = 'idle_compact_percent';
  static const minutesKey = 'idle_compact_minutes';

  /// From the store's values (null or unreadable: the defaults, 50% and 4 minutes).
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
///
/// With an idle wait under [cacheTtl] the compaction has to start while the prompt cache is warm:
/// if something is still going on when the wait runs out, it tries again every [retry] until
/// [margin] before the cache expires, and past that it gives up until the next activity (a
/// compaction on a cold cache costs a full read of the context). A longer wait (set in the store)
/// does not care about the cache: it just waits the whole time again.
class IdleCompaction {
  IdleCompaction({
    required this.settings,
    required this.contextUse,
    required this.quiet,
    required this.compact,
    this.log = _noLog,
    this.cacheTtl = promptCacheTtl,
    this.retry = const Duration(seconds: 5),
    this.margin = const Duration(seconds: 15),
  });

  /// How long Anthropic's prompt cache keeps the conversation after its last request.
  static const promptCacheTtl = Duration(minutes: 5);

  /// Read each time the wait starts, so a change applies from the next activity on.
  final IdleCompactionSettings Function() settings;
  final ContextUse? Function() contextUse;

  /// Nothing is going on: no turn, no voice, nobody speaking, nothing waiting for the brain.
  final bool Function() quiet;

  /// Starts the compaction; false when the brain can't now.
  final bool Function() compact;
  final void Function(String line) log;

  final Duration cacheTtl;
  final Duration retry;
  final Duration margin;

  static void _noLog(String _) {}

  Timer? _timer;

  /// Time since the last activity.
  final _since = Stopwatch();

  /// Something happened since the last compaction (or the start).
  bool _active = false;

  bool get waiting => _timer?.isActive ?? false;

  void activity() {
    _active = true;
    _since
      ..reset()
      ..start();
    _arm();
  }

  void _arm([Duration? after]) {
    _timer?.cancel();
    _timer = null;
    final s = settings();
    if (s.enabled) _timer = Timer(after ?? s.idle, () => _due(s));
  }

  void _due(IdleCompactionSettings s) {
    _timer = null;
    if (!_active) return;
    final warm = s.idle < cacheTtl;
    // Something still going on (the voice finishing, a message waiting): wait again, briefly
    // while the cache is still warm.
    if (!quiet()) {
      if (!warm) return _arm();
      if (_since.elapsed + retry <= cacheTtl - margin) return _arm(retry);
      _active = false;
      log('brain: not compacting: still busy when the prompt cache was about to expire');
      return;
    }
    final use = contextUse();
    if (use == null || use.fraction < s.threshold) return;
    _active = false;
    final idle = _span(_since.elapsed);
    if (compact()) {
      log(warm
          ? 'brain: compacting before the prompt cache expires ($idle idle), context at $use'
          : 'brain: compacting the conversation after $idle idle, context at $use');
    } else {
      log('brain: could not compact the conversation (context at $use)');
    }
  }

  /// "4 min", "4 min 5 s", "45 s".
  static String _span(Duration d) {
    final m = d.inMinutes, s = d.inSeconds % 60;
    if (m == 0) return '$s s';
    return s == 0 ? '$m min' : '$m min $s s';
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }
}
