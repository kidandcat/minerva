import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:flutter/foundation.dart';

import '../mcp/display_mcp_server.dart';
import '../app/host_platform.dart';
import '../store/secrets.dart';

/// One named value of a credential (e.g. username, password, token).
class VaultField {
  const VaultField(this.name, this.value, {this.secret = true});

  final String name;
  final String value;

  /// Secret values are scrubbed from every tool result (see [Vault.scrub]); plain ones (a
  /// username) are not, so they do not blank out ordinary text that happens to contain them.
  final bool secret;

  Map<String, Object?> toJson() => {'name': name, 'value': value, 'secret': secret};

  static VaultField fromJson(Map<String, Object?> j) =>
      VaultField('${j['name']}', '${j['value'] ?? ''}', secret: j['secret'] != false);
}

/// A saved credential: a slug name (`github`), a description and its fields.
class Credential {
  Credential(this.name, this.description, this.fields, {required this.updated});

  final String name;
  final String description;
  final List<VaultField> fields;
  final DateTime updated;

  Map<String, Object?> toJson() => {
        'name': name,
        'description': description,
        'fields': [for (final f in fields) f.toJson()],
        'updated': updated.millisecondsSinceEpoch,
      };

  static Credential fromJson(Map<String, Object?> j) => Credential(
        '${j['name']}',
        '${j['description'] ?? ''}',
        [for (final f in (j['fields'] as List? ?? const [])) VaultField.fromJson((f as Map).cast<String, Object?>())],
        updated: DateTime.fromMillisecondsSinceEpoch((j['updated'] as num?)?.toInt() ?? 0),
      );
}

class VaultException implements Exception {
  const VaultException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Minerva's own credential vault (design §3.9).
///
/// The brain never sees a value: it asks the user for credentials with a display form whose
/// submission goes straight here, refers to them as `{{vault:name.field}}` placeholders that the
/// app fills in ([substitute], [commandWithEnv]), and every tool result is scrubbed of the stored
/// secret values ([scrub]).
///
/// On disk (`<dataDir>/vault/`, mode 0700): `vault.bin` is the JSON of all credentials sealed
/// with AES-256-GCM (magic, 12-byte nonce, ciphertext, 16-byte tag). The random 32-byte key,
/// created on the first save, is the secret `vault_key` of [keys] (the login Keychain on the
/// Mac), so a copy of the directory is useless on its own. Without [keys] (tests) it is the file
/// `key` (mode 0600) beside the data; a key file from before the Keychain moves into [keys] on
/// open. Writes are atomic (temp file + rename).
///
/// A deleted credential goes to a trash kept in the same file for [trashDays] days, so a
/// deletion by mistake (or by a brain that was talked into it) can be undone with [restore].
class Vault extends ChangeNotifier {
  Vault._(this.dir, this.keys);

  /// The vault directory (`<dataDir>/vault`).
  final String dir;

  /// Where the key lives, or null for the key file.
  final SecretStore? keys;

  static const keyName = 'vault_key';

  String get keyPath => '$dir/key';
  String get dataPath => '$dir/vault.bin';

  static final _magic = utf8.encode('MNV1');
  static final _aad = utf8.encode('minerva-vault-v1');
  static final _aes = DartAesGcm.with256bits();

  /// `{{vault:name.field}}`.
  static final placeholder = RegExp(r'\{\{\s*vault:([A-Za-z0-9_-]+)\.([A-Za-z0-9_-]+)\s*\}\}');

  /// Credential and field names: slugs.
  static final _slug = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
  static final _fieldName = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  /// Secret values shorter than this are not scrubbed (they would match everywhere).
  static const minScrubLength = 4;

  final Map<String, Credential> _items = {};

  /// Deleted credentials, by name, with when they were deleted; purged after [trashDays].
  final Map<String, (Credential, DateTime)> _trash = {};
  static const trashDays = 30;

  /// The clock (tests move it).
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  SecretKey? _key;

  /// Why the vault could not be read (its file is then left untouched), or null.
  String? loadError;

  /// (text to find, placeholder), longest first.
  List<(String, String)> _scrubs = const [];
  _Scrubber _scrubber = _Scrubber.empty;

  Future<void> _writes = Future.value();

  /// Opens the vault in [dir] (nothing is created until the first save), its key in [keys].
  static Future<Vault> open(String dir, {SecretStore? keys}) async {
    final v = Vault._(dir, keys);
    try {
      await v._load();
    } catch (e) {
      v.loadError = 'the vault could not be read: $e';
      debugPrint('vault: ${v.loadError}');
    }
    v._rebuildScrubs();
    return v;
  }

  static String normalizeName(String name) => name.trim().toLowerCase();
  static bool validName(String name) => _slug.hasMatch(name);
  static bool validFieldName(String name) => _fieldName.hasMatch(name);

  List<Credential> get credentials => _items.values.toList()..sort((a, b) => a.name.compareTo(b.name));

  Credential? operator [](String name) => _items[normalizeName(name)];

  /// The value of `name.field`, or null.
  String? value(String name, String field) {
    final c = this[name];
    if (c == null) return null;
    for (final f in c.fields) {
      if (f.name == field) return f.value;
    }
    return null;
  }

  // ---------------------------------------------------------------- storage

  Future<void> _load() async {
    final data = File(dataPath);
    if (!data.existsSync()) {
      // A key without data (a vault that was never saved, or emptied by hand) is reused.
      final k = await _readKey();
      if (k != null) _key = SecretKey(k);
      return;
    }
    final keyBytes = await _readKey();
    if (keyBytes == null) throw const VaultException('vault.bin exists but its key is missing');
    _key = SecretKey(keyBytes);
    final plain = await decrypt(await data.readAsBytes(), _key!);
    final json = jsonDecode(utf8.decode(plain)) as Map<String, Object?>;
    for (final c in (json['credentials'] as List? ?? const [])) {
      final cred = Credential.fromJson((c as Map).cast<String, Object?>());
      _items[cred.name] = cred;
    }
    for (final t in (json['trash'] as List? ?? const [])) {
      final j = (t as Map).cast<String, Object?>();
      final cred = Credential.fromJson(j);
      _trash[cred.name] = (cred, DateTime.fromMillisecondsSinceEpoch((j['deleted'] as num?)?.toInt() ?? 0));
    }
  }

  /// Deleted credentials that can still be restored, newest first, with when each one goes.
  List<(Credential, DateTime)> get trash {
    _purgeTrash();
    return [for (final (c, at) in _trash.values) (c, at.add(const Duration(days: trashDays)))]
      ..sort((a, b) => b.$2.compareTo(a.$2));
  }

  /// Drops trashed credentials older than [trashDays]; true when one went.
  bool _purgeTrash() {
    final limit = now().subtract(const Duration(days: trashDays));
    final before = _trash.length;
    _trash.removeWhere((_, t) => t.$2.isBefore(limit));
    return _trash.length != before;
  }

  /// AES-256-GCM: magic + nonce + ciphertext + tag.
  static Future<Uint8List> encrypt(List<int> plain, SecretKey key) async {
    final box = await _aes.encrypt(plain, secretKey: key, aad: _aad);
    return Uint8List.fromList([..._magic, ...box.nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  static Future<List<int>> decrypt(Uint8List sealed, SecretKey key) async {
    const nonceLen = 12, tagLen = 16;
    final m = _magic.length;
    if (sealed.length < m + nonceLen + tagLen || !listEquals(sealed.sublist(0, m), _magic)) {
      throw const VaultException('not a Minerva vault file');
    }
    final box = SecretBox(
      sealed.sublist(m + nonceLen, sealed.length - tagLen),
      nonce: sealed.sublist(m, m + nonceLen),
      mac: Mac(sealed.sublist(sealed.length - tagLen)),
    );
    try {
      return await _aes.decrypt(box, secretKey: key, aad: _aad);
    } on SecretBoxAuthenticationError {
      throw const VaultException('the vault file does not match its key (or was modified)');
    }
  }

  /// The key's 32 bytes, or null when there is none yet. A key file left from before [keys]
  /// existed is moved there: written, read back, and only then deleted.
  Future<List<int>?> _readKey() async {
    final keyFile = File(keyPath);
    final store = keys;
    if (store == null) {
      if (!keyFile.existsSync()) return null;
      return _checkKey(await keyFile.readAsBytes());
    }
    final stored = await store.read(keyName);
    if (stored != null) {
      final bytes = _checkKey(base64Decode(stored));
      // A file left by an older build next to a key already moved: the moved one wins.
      if (keyFile.existsSync()) await _shred(keyFile);
      return bytes;
    }
    if (!keyFile.existsSync()) return null;
    final bytes = _checkKey(await keyFile.readAsBytes());
    await store.write(keyName, base64Encode(bytes));
    if (await store.read(keyName) != base64Encode(bytes)) {
      throw VaultException('the key could not be moved into the ${store.kind}');
    }
    await _shred(keyFile);
    debugPrint('vault: key moved into the ${store.kind}');
    return bytes;
  }

  static List<int> _checkKey(List<int> bytes) {
    if (bytes.length != 32) throw const VaultException('the vault key is not 32 bytes');
    return bytes;
  }

  /// Overwrites [f] before deleting it, so the old key is not left in the freed blocks.
  static Future<void> _shred(File f) async {
    final len = await f.length();
    await f.writeAsBytes(List<int>.filled(len, 0), flush: true);
    await f.delete();
  }

  Future<SecretKey> _ensureKey() async {
    final k = _key;
    if (k != null) return k;
    await _ensureDir();
    final r = Random.secure();
    final bytes = Uint8List.fromList(List<int>.generate(32, (_) => r.nextInt(256)));
    final store = keys;
    if (store != null) {
      await store.write(keyName, base64Encode(bytes));
    } else {
      await _atomicWrite(keyPath, bytes);
    }
    return _key = SecretKey(bytes);
  }

  Future<void> _ensureDir() async {
    final d = Directory(dir);
    if (!d.existsSync()) await d.create(recursive: true);
    await _chmod('700', dir);
  }

  /// Writes [bytes] to a temp file with mode 0600 and renames it over [path].
  static Future<void> _atomicWrite(String path, List<int> bytes) async {
    final tmp = File('$path.tmp-${DateTime.now().microsecondsSinceEpoch}');
    // Created empty and restricted before any secret byte goes in.
    await tmp.writeAsBytes(const [], flush: true);
    await _chmod('600', tmp.path);
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(path);
  }

  static Future<void> _chmod(String mode, String path) => HostPlatform.chmodStrict(
        mode,
        path,
        onError: (err) => VaultException('chmod $mode failed: $err'),
      );

  Future<void> _persist() {
    final done = _writes.then((_) async {
      final key = await _ensureKey();
      await _ensureDir();
      _purgeTrash();
      final json = jsonEncode({
        'version': 1,
        'credentials': [for (final c in credentials) c.toJson()],
        'trash': [
          for (final (c, at) in _trash.values) {...c.toJson(), 'deleted': at.millisecondsSinceEpoch},
        ],
      });
      await _atomicWrite(dataPath, await encrypt(utf8.encode(json), key));
    });
    _writes = done.catchError((_) {});
    return done;
  }

  /// Saves [fields] under [name]: fields given replace the ones with the same name, the others
  /// are kept ([replace]: dropped). Empty values are ignored.
  Future<Credential> save(String name, String description, List<VaultField> fields, {bool replace = false}) async {
    if (loadError != null) throw VaultException(loadError!);
    name = normalizeName(name);
    if (!validName(name)) throw VaultException('invalid credential name "$name" (use a slug like github)');
    final old = _items[name];
    final merged = <String, VaultField>{
      if (!replace)
        for (final f in old?.fields ?? const <VaultField>[]) f.name: f,
    };
    for (final f in fields) {
      if (!validFieldName(f.name)) throw VaultException('invalid field name "${f.name}"');
      if (f.value.isEmpty) continue;
      merged[f.name] = f;
    }
    final desc = description.trim().isNotEmpty ? description.trim() : (old?.description ?? '');
    final c = Credential(name, desc, merged.values.toList(), updated: DateTime.now());
    _items[name] = c;
    // Saved again: an older copy in the trash would only confuse a later restore.
    _trash.remove(name);
    _rebuildScrubs();
    try {
      await _persist();
    } finally {
      notifyListeners();
    }
    return c;
  }

  /// Moves [name] to the trash (see [restore]); false when there is no such credential.
  /// [trash] false deletes it for good (Minerva's own records, e.g. a sign-in being removed).
  Future<bool> delete(String name, {bool trash = true}) async {
    if (loadError != null) throw VaultException(loadError!);
    final c = _items.remove(normalizeName(name));
    if (c == null) return false;
    if (trash) _trash[c.name] = (c, now());
    // Values stay in the scrub list: a deleted secret may still be in outputs.
    try {
      await _persist();
    } finally {
      notifyListeners();
    }
    return true;
  }

  /// Brings [name] back from the trash; false when it is not there (never deleted, or purged).
  /// Refused while a credential with the same name exists.
  Future<bool> restore(String name) async {
    if (loadError != null) throw VaultException(loadError!);
    name = normalizeName(name);
    _purgeTrash();
    if (_items.containsKey(name)) throw VaultException('a credential "$name" already exists; delete it first');
    final t = _trash.remove(name);
    if (t == null) return false;
    _items[name] = t.$1;
    _rebuildScrubs();
    try {
      await _persist();
    } finally {
      notifyListeners();
    }
    return true;
  }

  // ---------------------------------------------------------------- placeholders

  /// The placeholders in [text] that name no stored value.
  List<String> unknown(String text) => [
        for (final m in placeholder.allMatches(text))
          if (value(m[1]!, m[2]!) == null) m[0]!,
      ];

  VaultException _unknownError(List<String> missing) => VaultException(
      'unknown vault placeholder${missing.length > 1 ? 's' : ''} ${missing.toSet().join(', ')} '
      '(see vault_list, or ask the user with vault_request)');

  /// [text] with every placeholder replaced by its value. Throws [VaultException] naming the
  /// unknown ones.
  String substitute(String text) {
    if (!text.contains('{{')) return text;
    final missing = unknown(text);
    if (missing.isNotEmpty) throw _unknownError(missing);
    return text.replaceAllMapped(placeholder, (m) => value(m[1]!, m[2]!)!);
  }

  /// A shell command with its placeholders turned into references to environment variables,
  /// and those variables' values. The values reach the child process through its environment,
  /// so they are not in its arguments (`ps`) nor in any shell history.
  ///
  /// The reference fits the quoting where the placeholder is: `"${V}"` unquoted, `${V}` inside
  /// double quotes, and `'"${V}"'` (close, expand, reopen) inside single quotes. Inside a
  /// here-document the double quotes of the unquoted form would be literal: use write_file for
  /// files instead.
  (String, Map<String, String>) commandWithEnv(String command, {bool? powershell}) {
    if (!command.contains('{{')) return (command, const {});
    final missing = unknown(command);
    if (missing.isNotEmpty) throw _unknownError(missing);
    final env = <String, String>{};
    final names = <String, String>{};
    final out = StringBuffer();
    var quote = '';
    var i = 0;
    while (i < command.length) {
      final m = placeholder.matchAsPrefix(command, i);
      if (m != null) {
        final v = names.putIfAbsent('${m[1]}.${m[2]}', () {
          final n = 'MINERVA_VAULT_${names.length + 1}';
          env[n] = value(m[1]!, m[2]!)!;
          return n;
        });
        final usePwsh = powershell ?? false;
        out.write(usePwsh
            ? switch (quote) {
                "'" => "' + \$env:$v + '",
                '"' => '\$(\$env:$v)',
                _ => '"\$(\$env:$v)"',
              }
            : switch (quote) {
                "'" => "'\"\${$v}\"'",
                '"' => '\${$v}',
                _ => '"\${$v}"',
              });
        i = m.end;
        continue;
      }
      final c = command[i];
      if (quote != "'" && c == r'\' && i + 1 < command.length) {
        out.write(command.substring(i, i + 2));
        i += 2;
        continue;
      }
      if (quote.isEmpty && (c == "'" || c == '"')) {
        quote = c;
      } else if (quote.isNotEmpty && c == quote) {
        quote = '';
      }
      out.write(c);
      i++;
    }
    return (out.toString(), env);
  }

  // ---------------------------------------------------------------- redaction

  /// Secrets that are not in the vault but reach commands anyway (the login environment's
  /// tokens and keys, see [isSecretName]): name → value. Scrubbed like stored ones.
  Map<String, String> _outside = const {};

  /// Names of environment variables that hold secrets.
  static final _secretName = RegExp(r'KEY|TOKEN|SECRET|PASSW|CREDENTIAL|_PAT$|_AUTH$|^AUTH', caseSensitive: false);

  static bool isSecretName(String name) => _secretName.hasMatch(name);

  /// Scrubs the secret-looking values of [env] (a login environment) from every result too.
  void scrubEnvironment(Map<String, String> env) {
    _outside = {
      for (final e in env.entries)
        if (isSecretName(e.key) && e.value.length >= 8 && !e.value.startsWith('/') && !e.value.contains(' '))
          e.key: e.value,
    };
    _rebuildScrubs();
  }

  /// Forms of [value] a command can print: as it is, in JSON, in a URL, reversed, in hex, and in
  /// base64 / base64url (the part that encodes the same whatever follows it, so `echo | base64`
  /// and padding don't matter).
  static Set<String> _forms(String value) {
    final json = jsonEncode(value);
    // Short values only as they are: their other forms would match ordinary text.
    if (value.length < 8) return {value, json.substring(1, json.length - 1), Uri.encodeComponent(value)};
    final bytes = utf8.encode(value);
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return {
      value,
      json.substring(1, json.length - 1),
      Uri.encodeComponent(value),
      String.fromCharCodes(value.runes.toList().reversed),
      hex,
      hex.toUpperCase(),
      ..._base64Forms(bytes),
    };
  }

  static Iterable<String> _base64Forms(List<int> bytes) sync* {
    final whole = bytes.length - bytes.length % 3;
    if (whole < 9) return;
    final b64 = base64.encode(bytes.sublist(0, whole));
    yield b64;
    yield b64.replaceAll('+', '-').replaceAll('/', '_');
  }

  void _rebuildScrubs() {
    final out = <String, String>{};
    for (final c in [..._items.values, for (final t in _trash.values) t.$1]) {
      final user = c.fields.where((f) => !f.secret && f.value.isNotEmpty).firstOrNull;
      for (final f in c.fields) {
        if (!f.secret || f.value.length < minScrubLength) continue;
        final ph = '{{vault:${c.name}.${f.name}}}';
        for (final s in _forms(f.value)) {
          out.putIfAbsent(s, () => ph);
        }
        // HTTP basic auth (curl -v prints it): base64 of user:password.
        if (user != null) {
          for (final s in _base64Forms(utf8.encode('${user.value}:${f.value}'))) {
            out.putIfAbsent(s, () => ph);
          }
        }
      }
    }
    for (final e in _outside.entries) {
      for (final s in _forms(e.value)) {
        out.putIfAbsent(s, () => '[secret from the environment: ${e.key}]');
      }
    }
    // Keep the values of deleted credentials too, until restart.
    for (final (s, ph) in _scrubs) {
      out.putIfAbsent(s, () => ph);
    }
    _scrubs = out.entries.map((e) => (e.key, e.value)).toList()..sort((a, b) => b.$1.length.compareTo(a.$1.length));
    _scrubber = _Scrubber.build(_scrubs);
  }

  /// Length of the longest tracked secret form (0 when none are registered).
  int get maxScrubLength => _scrubber.maxLength;

  /// [text] with every stored secret value replaced by its placeholder.
  String scrub(String text) => _scrubber.scrubRange(text, 0, text.length);

  /// Scrubs [text] across the full string so matches straddling [start] or [end] are detected,
  /// returning only the scrubbed slice covering `[start, end)`.
  String scrubRange(String text, int start, int end) => _scrubber.scrubRange(text, start, end);

  /// [r] with its text scrubbed (images cannot be).
  ToolResult scrubResult(ToolResult r) {
    final text = scrub(r.text);
    if (identical(text, r.text) || text == r.text) return r;
    return ToolResult(text, png: r.png, jpeg: r.jpeg, isError: r.isError, yielded: r.yielded);
  }
}

/// Single-pass Aho-Corasick multi-pattern scrubber over UTF-16 code units.
class _Scrubber {
  _Scrubber._(this._empty, this.maxLength);

  static final _Scrubber empty = _Scrubber.build(const []);

  final bool _empty;
  final int maxLength;
  final Int32List _rootAscii = Int32List(128);
  Map<int, int>? _rootOther;
  final List<int> _singleChar = [-1];
  final List<int> _singleNext = [0];
  final List<Map<int, int>?> _multi = [null];
  final List<int> _fail = [0];
  final List<int> _dict = [0];
  final List<int> _outLen = [0];
  final List<String?> _outPh = [null];

  factory _Scrubber.build(List<(String, String)> patterns) {
    var nonEmpty = false;
    var maxLen = 0;
    for (final (pat, _) in patterns) {
      if (pat.isNotEmpty) {
        nonEmpty = true;
        if (pat.length > maxLen) maxLen = pat.length;
      }
    }
    final s = _Scrubber._(!nonEmpty, maxLen);
    if (!nonEmpty) return s;

    for (final (pat, ph) in patterns) {
      if (pat.isEmpty) continue;
      var u = s._addRootChild(pat.codeUnitAt(0));
      for (var i = 1; i < pat.length; i++) {
        u = s._addChild(u, pat.codeUnitAt(i));
      }
      if (s._outLen[u] == 0) {
        s._outLen[u] = pat.length;
        s._outPh[u] = ph;
      }
    }

    final q = Queue<int>();
    for (var cu = 0; cu < 128; cu++) {
      final v = s._rootAscii[cu];
      if (v != 0) {
        s._fail[v] = 0;
        s._dict[v] = 0;
        q.add(v);
      }
    }
    final other = s._rootOther;
    if (other != null) {
      for (final v in other.values) {
        s._fail[v] = 0;
        s._dict[v] = 0;
        q.add(v);
      }
    }
    while (q.isNotEmpty) {
      final u = q.removeFirst();
      s._forEachChild(u, (cu, v) {
        var f = s._fail[u];
        while (f != 0 && s._goto(f, cu) == 0) {
          f = s._fail[f];
        }
        final failState = s._goto(f, cu);
        s._fail[v] = failState;
        s._dict[v] = s._outLen[failState] > 0 ? failState : s._dict[failState];
        q.add(v);
      });
    }
    return s;
  }

  int _newNode() {
    final id = _singleChar.length;
    _singleChar.add(-1);
    _singleNext.add(0);
    _multi.add(null);
    _fail.add(0);
    _dict.add(0);
    _outLen.add(0);
    _outPh.add(null);
    return id;
  }

  int _addRootChild(int cu) {
    if (cu < 128) {
      final next = _rootAscii[cu];
      if (next != 0) return next;
      final created = _newNode();
      _rootAscii[cu] = created;
      return created;
    }
    final other = _rootOther ??= <int, int>{};
    return other.putIfAbsent(cu, _newNode);
  }

  int _addChild(int u, int cu) {
    final sc = _singleChar[u];
    if (sc == -1) {
      final created = _newNode();
      _singleChar[u] = cu;
      _singleNext[u] = created;
      return created;
    }
    if (sc >= 0) {
      if (sc == cu) return _singleNext[u];
      final created = _newNode();
      _multi[u] = <int, int>{sc: _singleNext[u], cu: created};
      _singleChar[u] = -2;
      return created;
    }
    return _multi[u]!.putIfAbsent(cu, _newNode);
  }

  int _goto(int u, int cu) {
    if (u == 0) return cu < 128 ? _rootAscii[cu] : (_rootOther?[cu] ?? 0);
    final sc = _singleChar[u];
    if (sc == -1) return 0;
    if (sc >= 0) return sc == cu ? _singleNext[u] : 0;
    return _multi[u]![cu] ?? 0;
  }

  void _forEachChild(int u, void Function(int cu, int v) fn) {
    final sc = _singleChar[u];
    if (sc == -1) return;
    if (sc >= 0) {
      fn(sc, _singleNext[u]);
      return;
    }
    _multi[u]!.forEach(fn);
  }

  String scrubRange(String text, int keepStart, int keepEnd) {
    final n = text.length;
    final startClamp = keepStart < 0 ? 0 : (keepStart > n ? n : keepStart);
    final endClamp = keepEnd < 0 ? 0 : (keepEnd > n ? n : keepEnd);
    if (startClamp >= endClamp) return '';
    if (_empty) {
      return (startClamp == 0 && endClamp == n) ? text : text.substring(startClamp, endClamp);
    }

    var state = 0;
    List<(int, int, String)>? matches;
    for (var i = 0; i < n; i++) {
      final cu = text.codeUnitAt(i);
      while (state != 0 && _goto(state, cu) == 0) {
        state = _fail[state];
      }
      state = _goto(state, cu);
      if (_outLen[state] > 0) {
        (matches ??= []).add((i + 1 - _outLen[state], i + 1, _outPh[state]!));
      }
      var d = _dict[state];
      while (d != 0) {
        (matches ??= []).add((i + 1 - _outLen[d], i + 1, _outPh[d]!));
        d = _dict[d];
      }
    }

    if (matches == null) {
      return (startClamp == 0 && endClamp == n) ? text : text.substring(startClamp, endClamp);
    }

    final List<(int, int, String)> chosen;
    if (matches.length == 1) {
      chosen = matches;
    } else {
      matches.sort((a, b) {
        final lenCmp = (b.$2 - b.$1).compareTo(a.$2 - a.$1);
        return lenCmp != 0 ? lenCmp : a.$1.compareTo(b.$1);
      });
      final accepted = SplayTreeMap<int, (int, String)>();
      for (final (start, end, ph) in matches) {
        final prev = accepted.lastKeyBefore(end);
        if (prev != null && accepted[prev]!.$1 > start) continue;
        accepted[start] = (end, ph);
      }
      chosen = [
        for (final e in accepted.entries) (e.key, e.value.$1, e.value.$2),
      ];
    }

    final b = StringBuffer();
    var cursor = startClamp;
    for (final (start, end, ph) in chosen) {
      if (end <= startClamp) continue;
      if (start >= endClamp) break;
      if (start > cursor) b.write(text.substring(cursor, start));
      b.write(ph);
      cursor = end;
    }
    if (cursor < endClamp) b.write(text.substring(cursor, endClamp));
    return b.toString();
  }
}
