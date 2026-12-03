/// The wake word: while its mode is on, the assistant only takes utterances that begin with its
/// configured name (default "Minerva", or one of its allowed aliases; see [WakeWord.take]);
/// everything else is ignored.
class WakeWord {
  WakeWord({
    this.window = const Duration(seconds: 8),
    String name = defaultName,
    List<String>? aliases,
  })  : _name = normalizeName(name),
        _aliases = List.unmodifiable(
          normalizeAliases(
            aliases ?? defaultAliasesFor(normalizeName(name)),
            excludeName: normalizeName(name),
          ),
        ) {
    _matcher = _WakeMatcher(_name, _aliases);
  }

  /// Default assistant name and primary wake word.
  static const String defaultName = 'Minerva';

  /// Maximum length of the configured wake word or an alias entry.
  static const int maxEntryLength = 40;

  /// Default allowed aliases/mis-hearings for "Minerva" when no custom list is set.
  static const List<String> defaultMinervaAliases = [
    'Mi nerva',
    'Menerva',
    'Minelva',
    'Minera',
    'Minierba',
    'Minerve',
    'Minero',
    'Merva',
    'Nerva',
    'Mi merda',
    'Meneer vaan',
    'Mine er vaan',
    'Mine vaan',
    'Mir vahaa',
  ];

  /// After the wake word alone, the next utterance this soon is addressed to the assistant too.
  final Duration window;

  String _name;
  List<String> _aliases;
  late _WakeMatcher _matcher;
  DateTime? _armedUntil;

  /// Current primary name / wake word.
  String get name => _name;

  /// Current allowed aliases / variants.
  List<String> get aliases => _aliases;

  /// Updates the configured wake [name] and [aliases], resetting any pending armed window if
  /// either changed.
  void configure({required String name, required List<String> aliases}) {
    final nextName = normalizeName(name);
    final nextAliases = List<String>.unmodifiable(normalizeAliases(aliases, excludeName: nextName));
    if (nextName == _name && _listEquals(nextAliases, _aliases)) return;
    _name = nextName;
    _aliases = nextAliases;
    _matcher = _WakeMatcher(_name, _aliases);
    reset();
  }

  /// What [text] asks the assistant, without the wake word: empty after the wake word alone (the
  /// next utterance within [window] is addressed to it, judged at [speechStart] if given so long
  /// commands do not expire while being spoken), null when it is not addressed to it.
  ///
  /// Empty or punctuation-only transcripts do not disarm a pending wake word.
  String? take(String text, DateTime now, {DateTime? speechStart}) {
    if (!_wordy.hasMatch(text)) return null;
    final rest = stripText(text);
    final armed = _armedUntil;
    if (rest != null) {
      _armedUntil = rest.isEmpty ? now.add(window) : null;
      return rest;
    }
    _armedUntil = null;
    return armed != null && (speechStart ?? now).isBefore(armed) ? text : null;
  }

  /// [text] without the configured wake word near its start (empty when nothing else was said), or
  /// null when it does not begin with it.
  String? stripText(String text) => _matcher.strip(text);

  /// Forgets a pending wake word alone.
  void reset() => _armedUntil = null;

  /// Speech that began while the assistant is busy interrupts it at once (before it is
  /// transcribed): without the wake word mode, always; with it, only while it is speaking (anyone
  /// talking over its voice stops it, and [take] decides afterwards whether what they said is for
  /// it), not while it is still thinking, so other people's chatter does not cancel a question.
  static bool interrupts({required bool wakeActive, required bool busy, required bool speaking}) =>
      busy && (!wakeActive || speaking);

  /// The name may come after up to this many words ("oye", "y", "hola", "vale"…).
  static const maxBefore = 2;

  static final _word = RegExp(r'[\p{L}\p{N}]+', unicode: true);
  static final _after = RegExp(r'''^[\s,.;:!?…\-–—"'”’»)]*''');
  static final _wordy = RegExp(r'[\p{L}\p{N}]', unicode: true);
  static final _spaces = RegExp(r'\s+');
  static final _aliasSplit = RegExp(r'[,;\n]+');

  /// Whether [text] contains at least one letter or digit.
  static bool hasWord(String text) => _wordy.hasMatch(text);

  /// Lowercase and without accents, one character for one, so offsets match [text]'s.
  static String fold(String text) => _fold(text);

  /// Cleans [raw] into a valid assistant name, falling back to [defaultName] when empty or without
  /// letters/digits.
  static String normalizeName(String? raw) {
    final clean = _cleanEntry(raw);
    return clean.isEmpty ? defaultName : clean;
  }

  /// Whether [name] refers to the default "Minerva" identity.
  static bool isDefaultName(String name) => _fold(normalizeName(name)) == 'minerva';

  /// Default aliases for [name]: [defaultMinervaAliases] for "Minerva", empty otherwise.
  static List<String> defaultAliasesFor(String name) =>
      isDefaultName(name) ? defaultMinervaAliases : const [];

  /// Splits user-entered alias text (commas, semicolons, or lines) into cleaned alias entries.
  static List<String> parseAliases(String raw) => [
        for (final part in raw.split(_aliasSplit))
          if (_cleanEntry(part) case final item when item.isNotEmpty) item,
      ];

  /// Normalizes, deduplicates (case/accent-insensitively), and optionally removes [excludeName]
  /// from [raw].
  static List<String> normalizeAliases(Iterable<String> raw, {String? excludeName}) {
    final excluded = excludeName == null ? null : _fold(normalizeName(excludeName));
    final seen = <String>{};
    final out = <String>[];
    for (final item in raw) {
      final clean = _cleanEntry(item);
      if (clean.isEmpty) continue;
      final key = _fold(clean);
      if (excluded != null && key == excluded) continue;
      if (seen.add(key)) out.add(clean);
    }
    return out;
  }

  static String _cleanEntry(String? raw) {
    if (raw == null) return '';
    final collapsed = raw.trim().replaceAll(_spaces, ' ');
    if (collapsed.isEmpty || !_wordy.hasMatch(collapsed)) return '';
    return collapsed.length <= maxEntryLength
        ? collapsed
        : collapsed.substring(0, maxEntryLength).trim();
  }

  static bool _listEquals(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static final _defaultMatcher = _WakeMatcher(defaultName, defaultMinervaAliases);

  /// [text] without the wake word near its start (empty when nothing else was said), or null
  /// when it does not begin with it. Case, accents and punctuation don't matter. Loose on purpose:
  /// a false wake only lets one utterance through, a missed one makes the user repeat it.
  static String? strip(String text, {String name = defaultName, List<String>? aliases}) {
    if (aliases == null && isDefaultName(name)) return _defaultMatcher.strip(text);
    final n = normalizeName(name);
    final a = normalizeAliases(aliases ?? defaultAliasesFor(n), excludeName: n);
    return _WakeMatcher(n, a).strip(text);
  }

  /// Real words that sound close to "Minerva" ("mierda", "hierba", "me enerva", "minería", "mineral").
  static const _notName = {
    'mierda', 'hierba', 'ierba', 'yerba', 'enerba', 'mineria', 'minerias', 'mineral', 'minerales', //
  };

  /// How "Minerva" may end: in a vowel, or with an "n" after it ("Mine er vaan.").
  static final _nameEnd = RegExp(r'[aeo]n?$');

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

class _WakeMatcher {
  _WakeMatcher(String name, List<String> aliases)
      : isMinerva = WakeWord.isDefaultName(name),
        hasAliases = aliases.isNotEmpty {
    final nWords = [
      for (final m in WakeWord._word.allMatches(WakeWord._fold(name))) WakeWord._sound(m[0]!),
    ];
    nameJoined = WakeWord._squeeze(nWords.join());
    nameMaxSpan = nWords.length > 1 ? nWords.length + 1 : (nameJoined.length >= 5 ? 3 : 1);
    var maxSpan = nameMaxSpan;
    for (final a in aliases) {
      final aWords = [
        for (final m in WakeWord._word.allMatches(WakeWord._fold(a))) WakeWord._sound(m[0]!),
      ];
      if (aWords.isEmpty) continue;
      explicitAliasWords.addAll(aWords);
      final aJoined = WakeWord._squeeze(aWords.join());
      final singleWordOnly = aWords.length == 1 && aJoined.length <= 4;
      final aMaxSpan = aWords.length > 1 ? aWords.length + 1 : (aJoined.length >= 5 ? 3 : 1);
      if (aMaxSpan > maxSpan) maxSpan = aMaxSpan;
      final prev = aliasSpecs[aJoined];
      aliasSpecs[aJoined] = prev == null
          ? (singleWordOnly: singleWordOnly, maxSpan: aMaxSpan)
          : (
              singleWordOnly: prev.singleWordOnly && singleWordOnly,
              maxSpan: aMaxSpan > prev.maxSpan ? aMaxSpan : prev.maxSpan,
            );
    }
    totalMaxSpan = maxSpan;
  }

  final bool isMinerva;
  final bool hasAliases;
  late final String nameJoined;
  late final int nameMaxSpan;
  late final int totalMaxSpan;
  final Map<String, ({bool singleWordOnly, int maxSpan})> aliasSpecs = {};
  final Set<String> explicitAliasWords = {};

  String? strip(String text) {
    if (nameJoined.isEmpty) return null;
    final folded = WakeWord._fold(text);
    final words = WakeWord._word.allMatches(folded).toList();
    final sounds = [for (final w in words) WakeWord._sound(w[0]!)];
    for (var i = 0; i <= WakeWord.maxBefore && i < words.length; i++) {
      int? best;
      var bestRank = 100;
      var rawTogether = '';
      for (var j = i; j < i + totalMaxSpan && j < words.length; j++) {
        rawTogether += sounds[j];
        final span = j - i + 1;
        final slice = sounds.sublist(i, j + 1);
        if (isMinerva && slice.any((w) => WakeWord._notName.contains(w) && !explicitAliasWords.contains(w))) {
          continue;
        }
        final joined = WakeWord._squeeze(rawTogether);
        int? rank;
        if (span <= nameMaxSpan && joined == nameJoined) {
          rank = 0;
        } else if (aliasSpecs[joined] case final spec?
            when spec.singleWordOnly ? span == 1 : span <= spec.maxSpan) {
          rank = 1;
        } else if (nameJoined.length >= 5 && span <= nameMaxSpan) {
          if (isMinerva) {
            if (joined.startsWith(RegExp('[mn]')) &&
                WakeWord._nameEnd.hasMatch(joined) &&
                WakeWord._levenshtein(joined, nameJoined) == 1) {
              rank = 2;
            }
          } else {
            if (joined.length >= 4 &&
                joined != '${nameJoined}s' &&
                WakeWord._levenshtein(joined, nameJoined) == 1 &&
                (joined[0] == nameJoined[0] || (nameJoined.length >= 6 && joined == nameJoined.substring(1)))) {
              rank = 2;
            }
          }
        }
        if (rank != null && rank < bestRank) {
          best = j;
          bestRank = rank;
        }
      }
      if (best == null) continue;
      final end = words[best].end;
      final rest = text.substring(end + WakeWord._after.firstMatch(text.substring(end))!.end).trim();
      return WakeWord._wordy.hasMatch(rest) ? rest : '';
    }
    if (isMinerva && hasAliases) {
      for (var i = 0; i <= WakeWord.maxBefore && i < words.length; i++) {
        if (WakeWord._heardAlone(sounds.sublist(i))) return '';
        if (!WakeWord._fillers.contains(sounds[i])) break;
      }
    }
    return null;
  }
}
