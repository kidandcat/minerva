/// The wake word: while its mode is on, Minerva only takes utterances that begin with "Minerva"
/// (see [WakeWord.take]); everything else is ignored.
class WakeWord {
  WakeWord({this.window = const Duration(seconds: 8)});

  /// After "Minerva" alone, the next utterance this soon is addressed to her too.
  final Duration window;

  DateTime? _armedUntil;

  /// What [text] asks Minerva, without the wake word: empty after "Minerva" alone (the next
  /// utterance within [window] is hers), null when it is not addressed to her.
  String? take(String text, DateTime now) {
    final rest = strip(text);
    final armed = _armedUntil;
    _armedUntil = rest != null && rest.isEmpty ? now.add(window) : null;
    if (rest != null) return rest;
    return armed != null && now.isBefore(armed) ? text : null;
  }

  /// Forgets a pending "Minerva" alone.
  void reset() => _armedUntil = null;

  /// Speech that began while Minerva is busy interrupts her at once (before it is transcribed):
  /// without the wake word mode, always; with it, only while she is speaking (anyone talking
  /// over her voice stops it, and [take] decides afterwards whether what they said is for her),
  /// not while she is still thinking, so other people's chatter does not cancel a question.
  static bool interrupts({required bool wakeActive, required bool busy, required bool speaking}) =>
      busy && (!wakeActive || speaking);

  /// The name may come after up to this many words ("oye", "y", "hola", "vale"…).
  static const maxBefore = 2;

  static final _word = RegExp(r'[\p{L}\p{N}]+', unicode: true);
  static final _after = RegExp(r'''^[\s,.;:!?…\-–—"'”’»)]*''');
  static final _wordy = RegExp(r'[\p{L}\p{N}]', unicode: true);

  /// [text] without the wake word near its start (empty when nothing else was said), or null
  /// when it does not begin with it. Case, accents and punctuation don't matter.
  static String? strip(String text) {
    final folded = _fold(text);
    final words = _word.allMatches(folded).toList();
    if (words.length <= 2 && _misheardAlone.contains(words.map((w) => _sound(w[0]!)).join())) return '';
    for (var i = 0; i <= maxBefore && i < words.length; i++) {
      // The name heard as one word or split in two or three ("mi nerva", "miner va").
      int? best;
      var bestDistance = 3;
      var joined = '';
      for (var j = i; j < i + 3 && j < words.length; j++) {
        joined += _sound(words[j][0]!);
        final d = _distance(words.sublist(i, j + 1).map((w) => _sound(w[0]!)), joined);
        if (d != null && d < bestDistance) {
          best = j;
          bestDistance = d;
        }
      }
      if (best == null) continue;
      final end = words[best].end;
      final rest = text.substring(end + _after.firstMatch(text.substring(end))!.end).trim();
      return _wordy.hasMatch(rest) ? rest : '';
    }
    return null;
  }

  static const _name = 'minerba';

  /// Real words that sound close to the name ("mierda", "hierba", "me enerva", "minería").
  static const _notName = {'mierda', 'hierba', 'ierba', 'yerba', 'enerba', 'mineria', 'minerias'};

  static final _nameEnd = RegExp(r'[rl][bd]a$');

  /// "Minerva" said alone, too short for Parakeet to tell its language, comes out as English
  /// ("Me never.", "Mine of.", "Minerve."): taken as the name only when that is all that was said.
  static const _misheardAlone = {'meneber', 'mineber', 'mineof', 'menerbe', 'minerbe', 'minerb', 'menerb'};

  /// How far [joined] (the [words] together) is from the name, or null when it is not the name.
  /// Parakeet's spellings of it: "minerba", "menerva", "minelva", "minera" (one edit); with the
  /// start cut off or blurred, "merva", "nerva", "mi merda" (two, keeping the "rva" sound).
  static int? _distance(Iterable<String> words, String joined) {
    if (words.any(_notName.contains)) return null;
    if (!joined.startsWith(RegExp('[mn]')) || !joined.endsWith('a')) return null;
    final d = _levenshtein(joined, _name);
    if (d <= 1) return d;
    if (d == 2 && joined.length >= 5 && _nameEnd.hasMatch(joined)) return d;
    return null;
  }

  /// A word as it sounds in Spanish: "v" is "b".
  static String _sound(String word) => word.replaceAll('v', 'b').replaceAll('w', 'b');

  static int _levenshtein(String a, String b) {
    var prev = List<int>.generate(b.length + 1, (j) => j);
    for (var i = 1; i <= a.length; i++) {
      final cur = List<int>.filled(b.length + 1, 0)..[0] = i;
      for (var j = 1; j <= b.length; j++) {
        final sub = prev[j - 1] + (a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1) ? 0 : 1);
        final del = prev[j] + 1;
        final ins = cur[j - 1] + 1;
        cur[j] = sub < del ? (sub < ins ? sub : ins) : (del < ins ? del : ins);
      }
      prev = cur;
    }
    return prev[b.length];
  }

  static const _plain = {
    'á': 'a', 'é': 'e', 'í': 'i', 'ó': 'o', 'ú': 'u', 'ü': 'u', 'ï': 'i', //
    'à': 'a', 'è': 'e', 'ì': 'i', 'ò': 'o', 'ù': 'u', 'â': 'a', 'ê': 'e', 'î': 'i', 'ô': 'o',
  };

  /// Lowercase and without accents, one character for one, so offsets match [text]'s.
  static String _fold(String text) {
    final b = StringBuffer();
    for (final unit in text.codeUnits) {
      final c = String.fromCharCode(unit);
      final lower = c.toLowerCase();
      b.write(lower.length == 1 ? (_plain[lower] ?? lower) : c);
    }
    return b.toString();
  }
}
