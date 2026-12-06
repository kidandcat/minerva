import 'dart:convert';

/// A deterministic JSON filter evaluated on the host at 0 LLM tokens before a webhook is enriched,
/// rate-limited, or handed to a worker or the brain.
///
/// Paths use RFC 6901 JSON Pointers (`""` for the root, `/type`, `/data/from`, `/items/0/id`,
/// with `~1` for `/` and `~0` for `~`). Supported operators:
/// - `eq` (`==`): pointer exists and equals [value].
/// - `neq` (`!=`): pointer differs from [value] (when [value] is null: exists and is non-null).
/// - `regex` (`~=`): pointer exists as a scalar and matches [RegExp].
/// - `not_regex` (`!~=`): pointer is missing, non-scalar, or does not match [RegExp].
/// - `contains`: string substring match or JSON array element equality.
/// - `in`: pointer exists and equals at least one element of the [List] [value].
/// - `exists`: pointer resolves (or does not resolve when [value] is `false`).
class WebhookFilter {
  const WebhookFilter({required this.pointer, required this.op, this.value});

  final String pointer;
  final String op;
  final Object? value;

  static const ops = {'eq', 'neq', 'regex', 'not_regex', 'contains', 'in', 'exists'};
  static const maxFilters = 32;
  static const maxPatternLength = 500;

  static final _arrayIndex = RegExp(r'^(0|[1-9][0-9]*)$');
  static final _shorthand = RegExp(r'^(/[^\s]*|)\s*(==|!=|!~=|=~|~=)\s*(.+)$');

  /// Whether [p] is a valid RFC 6901 JSON Pointer (`""` or starting with `/`, with valid `~0`/`~1`).
  static bool validPointer(String p) {
    if (p.isNotEmpty && !p.startsWith('/')) return false;
    for (var i = 0; i < p.length; i++) {
      if (p[i] == '~') {
        if (i + 1 >= p.length || (p[i + 1] != '0' && p[i + 1] != '1')) return false;
        i++;
      }
    }
    return true;
  }

  /// Parses a filter from a shorthand string (`"/type == email.received"`) or map
  /// (`{"pointer": "/type", "op": "eq", "value": "email.received"}`).
  static (WebhookFilter?, String?) parse(Object? raw) {
    if (raw is String) return _parseString(raw);
    if (raw is Map) return _parseMap(raw);
    return (null, 'each filter must be a string ("/type == email.received") or object {pointer, op, value}');
  }

  static (WebhookFilter?, String?) _parseString(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return (null, 'empty filter');
    final m = _shorthand.firstMatch(s);
    if (m == null) {
      return (null, 'invalid filter "$s" (use e.g. "/type == email.received", !=, ~=, !~=)');
    }
    final pointer = m.group(1)!;
    final sym = m.group(2)!;
    final rhs = m.group(3)!.trim();
    final op = switch (sym) {
      '==' => 'eq',
      '!=' => 'neq',
      '~=' || '=~' => 'regex',
      '!~=' => 'not_regex',
      _ => '',
    };
    final Object? value = (op == 'regex' || op == 'not_regex') ? rhs : _parseScalar(rhs);
    return _validate(pointer, op, value, hasValue: true);
  }

  static Object? _parseScalar(String rhs) {
    if (rhs == 'true') return true;
    if (rhs == 'false') return false;
    if (rhs == 'null') return null;
    if (rhs.startsWith('"') && rhs.endsWith('"') && rhs.length >= 2) {
      try {
        final decoded = jsonDecode(rhs);
        if (decoded is String) return decoded;
      } catch (_) {}
    }
    if (RegExp(r'^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$').hasMatch(rhs)) {
      final n = num.tryParse(rhs);
      if (n != null) return n;
    }
    return rhs;
  }

  static (WebhookFilter?, String?) _parseMap(Map raw) {
    if (raw['pointer'] is! String) return (null, 'filter needs string "pointer"');
    final pointer = raw['pointer'] as String;
    final rawOp = raw['op'];
    String? op = rawOp == null ? null : '$rawOp';
    Object? value = raw['value'];
    var hasValue = raw.containsKey('value');

    if (op == null) {
      if (raw.containsKey('equals')) {
        op = 'eq';
        value = raw['equals'];
        hasValue = true;
      } else if (raw.containsKey('regex')) {
        op = 'regex';
        value = raw['regex'];
        hasValue = true;
      } else if (raw.containsKey('not_regex')) {
        op = 'not_regex';
        value = raw['not_regex'];
        hasValue = true;
      } else if (raw.containsKey('contains')) {
        op = 'contains';
        value = raw['contains'];
        hasValue = true;
      } else if (raw.containsKey('in')) {
        op = 'in';
        value = raw['in'];
        hasValue = true;
      } else if (raw.containsKey('exists')) {
        op = 'exists';
        value = raw['exists'];
        hasValue = true;
      } else if (hasValue) {
        op = 'eq';
      }
    }
    if (op == null || op.isEmpty) return (null, 'filter on "$pointer" needs "op" (${ops.join(', ')})');
    return _validate(pointer, op, value, hasValue: hasValue);
  }

  static (WebhookFilter?, String?) _validate(String pointer, String op, Object? value, {required bool hasValue}) {
    if (!validPointer(pointer)) {
      return (null, 'invalid JSON pointer "$pointer" (must be "" or start with /)');
    }
    if (!ops.contains(op)) {
      return (null, 'unknown filter op "$op" (use ${ops.join(', ')})');
    }
    switch (op) {
      case 'eq' || 'neq' || 'contains':
        if (!hasValue) return (null, 'filter "$pointer" ($op) needs a value');
      case 'regex' || 'not_regex':
        if (value is! String || value.isEmpty) {
          return (null, 'filter "$pointer" ($op) needs a non-empty pattern string');
        }
        if (value.length > maxPatternLength) {
          return (null, 'filter "$pointer" ($op) regex is over $maxPatternLength chars');
        }
        try {
          RegExp(value);
        } on FormatException catch (e) {
          return (null, 'invalid regex on "$pointer": ${e.message}');
        }
      case 'in':
        if (value is! List) return (null, 'filter "$pointer" (in) needs an array value');
      case 'exists':
        if (value != null && value is! bool) {
          return (null, 'filter "$pointer" (exists) value must be true or false');
        }
        return (WebhookFilter(pointer: pointer, op: op, value: value ?? true), null);
    }
    return (WebhookFilter(pointer: pointer, op: op, value: value), null);
  }

  /// Parses a list of filters (up to [maxFilters]).
  static (List<WebhookFilter>?, String?) parseList(Object? raw) {
    if (raw is! List) return (null, 'filters must be an array');
    if (raw.length > maxFilters) return (null, 'at most $maxFilters filters allowed');
    final out = <WebhookFilter>[];
    for (final item in raw) {
      final (f, err) = parse(item);
      if (err != null) return (null, err);
      out.add(f!);
    }
    return (out, null);
  }

  static WebhookFilter? fromJson(Object? j) => parse(j).$1;

  Map<String, dynamic> toJson() => {
        'pointer': pointer,
        'op': op,
        if (op != 'exists' || value != null) 'value': value,
      };

  /// Resolves [pointer] inside decoded JSON [doc] according to RFC 6901.
  static (bool found, Object? value) resolvePointer(Object? doc, String pointer) {
    if (!validPointer(pointer)) return (false, null);
    if (pointer.isEmpty) return (true, doc);
    var cur = doc;
    for (final seg in pointer.substring(1).split('/')) {
      final token = seg.replaceAllMapped(RegExp(r'~([01])'), (m) => m[1] == '1' ? '/' : '~');
      if (cur is Map) {
        if (!cur.containsKey(token)) return (false, null);
        cur = cur[token];
      } else if (cur is List) {
        if (!_arrayIndex.hasMatch(token)) return (false, null);
        final idx = int.tryParse(token);
        if (idx == null || idx < 0 || idx >= cur.length) return (false, null);
        cur = cur[idx];
      } else {
        return (false, null);
      }
    }
    return (true, cur);
  }

  /// Evaluates this filter against a decoded JSON document [doc].
  ({bool matched, String detail}) evaluate(Object? doc) {
    final (found, actual) = resolvePointer(doc, pointer);
    final actualDesc = found ? 'got ${_fmt(actual)}' : 'missing';
    final bool ok;
    switch (op) {
      case 'eq':
        ok = found && _deepEquals(actual, value);
      case 'neq':
        ok = value == null ? (found && actual != null) : (!found || !_deepEquals(actual, value));
      case 'regex':
        ok = found && actual != null && actual is! Map && actual is! List && RegExp(value as String).hasMatch('$actual');
      case 'not_regex':
        ok = !(found && actual != null && actual is! Map && actual is! List && RegExp(value as String).hasMatch('$actual'));
      case 'contains':
        if (!found) {
          ok = false;
        } else if (actual is String && value is String) {
          ok = actual.contains(value as String);
        } else if (actual is List) {
          ok = actual.any((e) => _deepEquals(e, value));
        } else {
          ok = false;
        }
      case 'in':
        ok = found && value is List && (value as List).any((e) => _deepEquals(actual, e));
      case 'exists':
        ok = value == false ? !found : found;
      default:
        ok = false;
    }
    return (matched: ok, detail: '$this ($actualDesc)');
  }

  /// Evaluates all [filters] (AND semantics) against raw webhook event [ev].
  static ({bool passed, List<({WebhookFilter filter, bool matched, String detail})> results, String? reason})
      evaluateAll(List<WebhookFilter> filters, Map<String, dynamic> ev) {
    if (filters.isEmpty) return (passed: true, results: const [], reason: null);
    if (ev['base64'] == true) {
      return (passed: false, results: const [], reason: 'body is base64 (not JSON)');
    }
    final Object? doc;
    try {
      doc = jsonDecode('${ev['body'] ?? ''}');
    } catch (_) {
      return (passed: false, results: const [], reason: 'body is not valid JSON');
    }
    final results = <({WebhookFilter filter, bool matched, String detail})>[];
    String? reason;
    for (final f in filters) {
      final r = f.evaluate(doc);
      results.add((filter: f, matched: r.matched, detail: r.detail));
      if (!r.matched && reason == null) reason = r.detail;
    }
    return (passed: reason == null, results: results, reason: reason);
  }

  static bool _deepEquals(Object? a, Object? b) {
    if (identical(a, b)) return true;
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_deepEquals(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final e in a.entries) {
        if (!b.containsKey(e.key) || !_deepEquals(e.value, b[e.key])) return false;
      }
      return true;
    }
    return a == b;
  }

  static String _fmt(Object? v) {
    try {
      return jsonEncode(v);
    } catch (_) {
      return '$v';
    }
  }

  @override
  String toString() => switch (op) {
        'eq' => '$pointer == ${_fmt(value)}',
        'neq' => '$pointer != ${_fmt(value)}',
        'regex' => '$pointer ~= $value',
        'not_regex' => '$pointer !~= $value',
        'contains' => '$pointer contains ${_fmt(value)}',
        'in' => '$pointer in ${_fmt(value)}',
        'exists' => value == false ? '$pointer missing' : '$pointer exists',
        _ => '$pointer $op ${_fmt(value)}',
      };
}
