/// The wake word: while its mode is on, Minerva only takes utterances that begin with "Minerva"
/// (see [WakeWord.take]); everything else is ignored.
class WakeWord {
  WakeWord({this.window = const Duration(seconds: 8)});

  /// After "Minerva" alone, the next utterance this soon is addressed to her too.
  final Duration window;

  DateTime? _armedUntil;

  /// What [text] asks Minerva, without the wake word: empty after "Minerva" alone (the next
  /// utterance within [window] is hers, judged at [speechStart] if given so long commands do not
  /// expire while being spoken), null when it is not addressed to her.
  ///
  /// Empty or punctuation-only transcripts do not disarm a pending wake word.
  String? take(String text, DateTime now, {DateTime? speechStart}) {
    if (!_wordy.hasMatch(text)) return null;
    final rest = strip(text);
    final armed = _armedUntil;
    if (rest != null) {
      _armedUntil = rest.isEmpty ? now.add(window) : null;
      return rest;
    }
    _armedUntil = null;
    return armed != null && (speechStart ?? now).isBefore(armed) ? text : null;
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
  /// when it does not begin with it. Case, accents and punctuation don't matter. Loose on purpose:
  /// a false "Minerva" only lets one utterance through, a missed one makes the user repeat it.
  static String? strip(String text) {
    final folded = _fold(text);
    final words = _word.allMatches(folded).toList();
    final sounds = [for (final w in words) _sound(w[0]!)];
    for (var i = 0; i <= maxBefore && i < words.length; i++) {
      // The name heard as one word or split in two or three ("mi nerva", "miner va").
      int? best;
      var bestDistance = 3;
      var joined = '';
      for (var j = i; j < i + 3 && j < words.length; j++) {
        joined += sounds[j];
        final d = _distance(sounds.sublist(i, j + 1), joined);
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
    for (var i = 0; i <= maxBefore && i < words.length; i++) {
      if (_heardAlone(sounds.sublist(i))) return '';
      if (!_fillers.contains(sounds[i])) break;
    }
    return null;
  }

  static const _name = 'minerba';

  /// Real words that sound close to the name ("mierda", "hierba", "me enerva", "minería", "mineral").
  static const _notName = {
    'mierda', 'hierba', 'ierba', 'yerba', 'enerba', 'mineria', 'minerias', 'mineral', 'minerales', //
  };

  /// How the name may end: in a vowel, or with an "n" after it ("Mine er vaan.").
  static final _nameEnd = RegExp(r'[aeo]n?$');

  /// Two edits away it is still the name when its "rva" is heard ("merva", "nerva", "mi merda",
  /// "meneer vaan", "mir vahaa"), when only the "r" was lost ("mine vaan") or as "minero".
  static final _nearName = RegExp(r'([rl][bd]|neb)[aeo]n?$|^m[ie]ner[aeo]$');

  /// "Minerva" said alone is too short for Parakeet to tell its language: it comes out as English
  /// or Finnish ("Me never.", "Mine of.", "Meneer vaan.", "Mine vähän.", "Niin, va.", "Mir vahaa?",
  /// "Minima.", "Mine."). A whole utterance of up to three short words (after up to [maxBefore]
  /// [_fillers]) that starts like it, "mi/me" + "n", "mi/me" + "r…v" or "ni/ne" + "n/r", counts as the
  /// name: Parakeet's slips that way are far more common than someone saying just that to another.
  static final _aloneStart = RegExp(r'^(m[iey]+n|m[iey]+r[aeiou]*b|n[iey]+[nr])');

  /// What may come before such an utterance ("Oye, mine vaan."), as [_sound] writes it.
  static const _fillers = {
    'oye', 'oe', 'ey', 'ei', 'e', 'ola', 'ello', 'y', 'i', 'a', 'bale', 'ok', 'okay', 'pues', 'bueno', 'ber', 'm', 'mm',
  };

  /// Longest such utterance, in letters ("minerban", "minetaba").
  static const _aloneLetters = 10;

  static bool _heardAlone(List<String> words) {
    if (words.isEmpty || words.length > 3 || words.any(_notName.contains)) return false;
    final joined = _squeeze(words.join());
    return joined.length <= _aloneLetters && _aloneStart.hasMatch(joined);
  }

  /// How far [together] (the [words] joined) is from the name, or null when it is not the name.
  /// Parakeet's spellings of it: "minerba", "menerva", "minelva", "minera", "minierba" (one edit);
  /// with the start cut off or blurred, "merva", "nerva", "mi merda", "meneer vaan" (two).
  static int? _distance(Iterable<String> words, String together) {
    if (words.any(_notName.contains)) return null;
    final joined = _squeeze(together);
    if (!joined.startsWith(RegExp('[mn]')) || !_nameEnd.hasMatch(joined)) return null;
    final d = _levenshtein(joined, _name);
    if (d <= 1) return d;
    if (d == 2 && joined.length >= 5 && _nearName.hasMatch(joined)) return d;
    return null;
  }

  /// A word as it sounds in Spanish: "v" is "b" and "h" is silent.
  static String _sound(String word) => word.replaceAll(RegExp('[vw]'), 'b').replaceAll('h', '');

  /// Without doubled letters: Parakeet's Finnish spellings stretch vowels ("meneer", "vaan").
  static String _squeeze(String s) => s.replaceAllMapped(RegExp(r'(.)\1+'), (m) => m[1]!);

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
    'ä': 'a', 'ë': 'e', 'ö': 'o', 'å': 'a', 'ø': 'o', // Parakeet's Finnish/Nordic guesses ("Minnetä").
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
