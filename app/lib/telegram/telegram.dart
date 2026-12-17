import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../l10n/l10n.dart';

class TelegramException implements Exception {
  TelegramException(this.code, this.message);

  /// Telegram's error_code (HTTP status), 0 for network errors.
  final int code;
  final String message;

  @override
  String toString() => 'telegram $code: $message';
}

class _FileTooLargeException implements Exception {
  _FileTooLargeException([this.size]);
  final int? size;
}

/// An inline button click from the user's private Telegram chat.
class TelegramCallbackQuery {
  const TelegramCallbackQuery({
    required this.id,
    required this.data,
    this.messageId,
    this.messageText,
  });

  final String id;
  final String data;
  final int? messageId;
  final String? messageText;
}

/// The written channel: a Telegram bot the user chats with when they can't talk or listen
/// (docs/design.md §3.10).
///
/// It long-polls getUpdates from the Mac (no public webhook needed). Only messages from [chatId]
/// reach the brain, through [onMessage]; anything else is ignored without an answer. The token is
/// read from the vault at each request ([token]), so a token saved or replaced while the app runs
/// is picked up by [restart].
///
/// A token that has a webhook set (or another program polling it) gets 409 from getUpdates: the
/// webhook is left alone (it belongs to whatever set it) and polling retries every few minutes.
class Telegram extends ChangeNotifier {
  Telegram({
    required this.token,
    required this.chatId,
    required this.dir,
    required this.onMessage,
    this.onCallbackQuery,
    this.transcribe,
    this.offset = 0,
    this.onOffset,
    bool lastSentProactive = false,
    this.onLastSentProactive,
    this.api = 'https://api.telegram.org',
    http.Client Function()? client,
  })  : _lastProactive = lastSentProactive,
        _newClient = client ?? http.Client.new;

  /// The bot's token (null or empty: Telegram is off).
  final String? Function() token;

  /// The only chat whose messages are taken (the user's private chat with the bot).
  final int? Function() chatId;

  /// Where photos, videos and files the user sends are saved (`<dir>/files`).
  final String dir;

  /// A message from the user, as the brain gets it (without the `[telegram]` tag).
  final void Function(String text) onMessage;

  /// An inline keyboard button press from the user's private chat.
  final FutureOr<void> Function(TelegramCallbackQuery query)? onCallbackQuery;

  /// The transcript of a saved voice note or audio file (empty when there is no speech in it), by
  /// the local speech recognizer. Null: audio gets the "not supported" answer.
  final Future<String> Function(String path)? transcribe;

  /// The next update to ask for; [onOffset] is told each new one, to keep it across restarts.
  int offset;
  final void Function(int offset)? onOffset;

  /// Whether the latest Telegram chat activity was an outgoing proactive suggestion from Minerva.
  /// Persisted via [onLastSentProactive] so restarts preserve the anti-spam guard.
  bool _lastProactive;
  bool get lastSentProactive => _lastProactive;
  final void Function(bool proactive)? onLastSentProactive;

  void _setLastSentProactive(bool proactive) {
    if (_lastProactive == proactive) return;
    _lastProactive = proactive;
    onLastSentProactive?.call(proactive);
  }

  final String api;
  final http.Client Function() _newClient;
  late http.Client _client = _newClient();

  /// Polling works.
  bool online = false;

  /// Why it does not (no token, token rejected, webhook set…), or null.
  String? error;

  bool _running = false;
  bool _closed = false;
  String? _polledToken;
  Completer<void> _wake = Completer<void>();
  Future<void> _sends = Future.value();
  int _failures = 0;

  /// A token is saved.
  bool get configured => (token() ?? '').isNotEmpty;

  /// Minerva can write to the user: a token and their chat are saved.
  bool get reachable => configured && chatId() != null;

  /// A worker report, routine, webhook or other notice (not something the user did) is answered
  /// on Telegram, not spoken, when the chat is [reachable] and the user is not at the Mac: they
  /// last wrote on Telegram, or nobody hears the Mac, because Minerva's window is closed (the app
  /// runs in the background without its mic and voice) and no phone is connected. The orb
  /// counts as open: the user is at the Mac working in other apps.
  static bool answersNotice({
    required bool reachable,
    required bool lastOnTelegram,
    required bool windowOpen,
    required bool onPhone,
  }) =>
      reachable && (lastOnTelegram || (!windowOpen && !onPhone));

  /// The tag after the time in a turn's message to the brain, which also says where the answer
  /// goes. [telegram]: the turn is answered on Telegram anyway (a message from there, or a notice
  /// while the user is away); [phone]: the phone's tag, or empty. While Minerva is [muted] (nobody
  /// can hear the Mac) a turn that would be spoken is written on Telegram instead
  /// (`[telegram] [muted]`) when the chat is [reachable]; without a chat it is held and told when
  /// the sound comes back ([mutedNote]).
  static String turnTag({
    required bool telegram,
    required bool muted,
    required bool reachable,
    String phone = '',
    String mutedNote = '',
  }) {
    if (telegram) return ' [telegram]';
    if (!muted) return phone;
    return reachable ? ' [telegram] [muted]' : '$phone $mutedNote';
  }

  /// Starts polling (in the background; it waits while there is no token).
  void start() {
    if (_running) return;
    _running = true;
    unawaited(_loop());
  }

  /// Polls again at once with the current token (it was saved, replaced or deleted).
  void restart() {
    if (token() == _polledToken && online) return;
    _client.close();
    _client = _newClient();
    if (!_wake.isCompleted) _wake.complete();
  }

  Future<void> _sleep(Duration d) => Future.any([Future<void>.delayed(d), _wake.future]);

  Future<void> _loop() async {
    while (!_closed) {
      if (_wake.isCompleted) _wake = Completer<void>();
      final t = token() ?? '';
      _polledToken = t;
      if (t.isEmpty) {
        _setState(false, null);
        await _wake.future;
        continue;
      }
      try {
        final updates = await _call('getUpdates', {
          'offset': offset,
          'timeout': 50,
          'allowed_updates': ['message', 'callback_query'],
        }, timeout: const Duration(seconds: 65));
        _failures = 0;
        _setState(true, null);
        for (final u in updates as List) {
          final m = u as Map<String, dynamic>;
          offset = (m['update_id'] as num).toInt() + 1;
          onOffset?.call(offset);
          final msg = m['message'];
          if (msg is Map<String, dynamic>) await _onUpdate(msg);
          final cb = m['callback_query'];
          if (cb is Map<String, dynamic>) await _onCallbackQuery(cb);
        }
      } on TelegramException catch (e) {
        if (_closed || _wake.isCompleted) continue;
        debugPrint('telegram: $e');
        if (e.code == 401 || e.code == 404) {
          // The token is wrong or revoked: wait until it changes.
          _setState(false, strings.telegramBadToken);
          await _wake.future;
        } else if (e.code == 409) {
          // A webhook is set or another program polls this bot: never take it over.
          _setState(false, strings.telegramConflict);
          await _sleep(const Duration(minutes: 5));
        } else {
          _setState(false, e.message);
          await _sleep(_backoff());
        }
      } catch (e) {
        if (_closed || _wake.isCompleted) continue;
        debugPrint('telegram: ${_scrub('$e')}');
        _setState(false, _scrub('$e'));
        await _sleep(_backoff());
      }
    }
  }

  Duration _backoff() => Duration(seconds: 2 << (_failures++).clamp(0, 5));

  void _setState(bool online, String? error) {
    if (this.online == online && this.error == error) return;
    this.online = online;
    this.error = error;
    notifyListeners();
  }

  Future<void> _onUpdate(Map<String, dynamic> m) async {
    final chat = (m['chat'] as Map?)?['id'];
    final type = (m['chat'] as Map?)?['type'];
    final from = (m['from'] as Map?)?['id'];
    final allowed = chatId();
    // Only the user's private chat with the bot, written by the user: in a group (should the
    // configured chat ever become one) every member could give orders.
    if (allowed == null || chat != allowed || type != 'private' || from != allowed) {
      // Not the user: no answer at all, so the bot gives nothing away.
      debugPrint('telegram: ignored a message from chat $chat ($type)${allowed == null ? ' (no chat configured)' : ''}');
      return;
    }
    _setLastSentProactive(false);
    final text = '${m['text'] ?? m['caption'] ?? ''}'.trim();
    final hearing = transcribe != null;
    int? sizeOf(Map obj) => (obj['file_size'] as num?)?.toInt();
    String? saved;
    String? kind;
    String? tooLarge;
    try {
      if (m['photo'] is List && (m['photo'] as List).isNotEmpty) {
        final p = _bestPhoto(m['photo'] as List);
        kind = 'photo';
        saved = await _download(p['file_id'] as String, m, 'jpg', fileSize: sizeOf(p));
      } else if (m['voice'] is Map && hearing) {
        final v = m['voice'] as Map;
        kind = 'voice';
        saved = await _download(v['file_id'] as String, m, null, fileSize: sizeOf(v));
      } else if (m['audio'] is Map && hearing) {
        final a = m['audio'] as Map;
        kind = 'audio';
        saved = await _download(
          a['file_id'] as String,
          m,
          null,
          name: a['file_name'] as String?,
          fileSize: sizeOf(a),
        );
      } else if (m['video'] is Map) {
        final v = m['video'] as Map;
        kind = 'video';
        saved = await _download(
          v['file_id'] as String,
          m,
          null,
          name: v['file_name'] as String?,
          fileSize: sizeOf(v),
          defaultExt: _videoExt(v['mime_type'] as String?),
        );
      } else if (m['video_note'] is Map) {
        final vn = m['video_note'] as Map;
        kind = 'video_note';
        saved = await _download(
          vn['file_id'] as String,
          m,
          null,
          fileSize: sizeOf(vn),
          defaultExt: 'mp4',
        );
      } else if (m['animation'] is Map) {
        final a = m['animation'] as Map;
        kind = 'animation';
        saved = await _download(
          a['file_id'] as String,
          m,
          null,
          name: a['file_name'] as String?,
          fileSize: sizeOf(a),
          defaultExt: _videoExt(a['mime_type'] as String?),
        );
      } else if (m['document'] is Map) {
        final d = m['document'] as Map;
        final mime = '${d['mime_type'] ?? ''}'.toLowerCase();
        // A recording sent as a file is still audio; a video sent as a file is still video.
        if (hearing && mime.startsWith('audio/')) {
          kind = 'audio';
        } else if (mime.startsWith('video/')) {
          kind = 'video';
        } else {
          kind = 'file';
        }
        saved = await _download(
          d['file_id'] as String,
          m,
          null,
          name: d['file_name'] as String?,
          fileSize: sizeOf(d),
          defaultExt: kind == 'video' ? _videoExt(d['mime_type'] as String?) : null,
        );
      }
    } on _FileTooLargeException catch (e) {
      final label = switch (kind) {
        'voice' => 'voice note',
        'audio' => 'audio file',
        'video_note' => 'video note',
        _ => kind ?? 'file',
      };
      final size = e.size != null ? '${_mb(e.size!)} ' : '';
      tooLarge = "($label not downloaded: ${size}exceeds Telegram's 20 MB bot download limit)";
    } catch (e) {
      debugPrint('telegram: could not download the $kind: ${_scrub('$e')}');
      await send(strings.telegramDownloadFailed);
      return;
    }
    if (tooLarge != null) {
      onMessage(text.isEmpty ? tooLarge : '$tooLarge $text');
      return;
    }
    if (kind == null && text.isEmpty) {
      // Stickers, locations… (and audio without a recognizer): nothing the brain can take yet.
      await send(strings.telegramUnsupported);
      return;
    }
    final b = StringBuffer();
    if (kind == 'voice' || kind == 'audio') {
      unawaited(typing());
      final String transcript;
      try {
        transcript = (await transcribe!(saved!)).trim();
      } catch (e) {
        debugPrint('telegram: could not transcribe the $kind: $e');
        await send(strings.telegramTranscribeFailed);
        return;
      }
      if (transcript.isEmpty && text.isEmpty) {
        await send(strings.telegramNoSpeech);
        return;
      }
      b.write('(${kind == 'voice' ? 'voice note' : 'audio file'} transcribed by speech recognition, '
          'so it may have recognition errors; audio saved at $saved) ');
      if (text.isNotEmpty) b.write('$text\nTranscript: ');
      b.write(transcript.isEmpty ? '(no speech in it)' : transcript);
      onMessage(b.toString().trim());
      return;
    }
    if (saved != null) {
      b.write(switch (kind) {
        'photo' => '(photo saved at $saved; look at it with read_file) ',
        'video' => '(video saved at $saved) ',
        'video_note' => '(video note saved at $saved) ',
        'animation' => '(animation saved at $saved) ',
        _ => '(file saved at $saved) ',
      });
    }
    b.write(text);
    onMessage(b.toString().trim());
  }

  Future<void> _onCallbackQuery(Map<String, dynamic> cb) async {
    final allowed = chatId();
    final from = (cb['from'] as Map?)?['id'];
    final msg = cb['message'] as Map<String, dynamic>?;
    final chat = (msg?['chat'] as Map?)?['id'];
    final type = (msg?['chat'] as Map?)?['type'];
    if (allowed == null || from != allowed || chat != allowed || type != 'private') {
      debugPrint(
        'telegram: ignored a callback_query from chat $chat ($type)${allowed == null ? ' (no chat configured)' : ''}',
      );
      return;
    }
    final id = '${cb['id'] ?? ''}'.trim();
    final data = '${cb['data'] ?? ''}'.trim();
    if (id.isEmpty) return;
    _setLastSentProactive(false);
    final query = TelegramCallbackQuery(
      id: id,
      data: data,
      messageId: (msg?['message_id'] as num?)?.toInt(),
      messageText: msg?['text'] as String?,
    );
    try {
      await onCallbackQuery?.call(query);
    } catch (e) {
      debugPrint('telegram: callback_query handler failed: ${_scrub('$e')}');
    }
  }

  /// The largest size up to about 1600 px, else the smallest (Telegram lists them smallest first).
  static Map<String, dynamic> _bestPhoto(List sizes) {
    Map<String, dynamic> best = sizes.first as Map<String, dynamic>;
    for (final s in sizes.cast<Map<String, dynamic>>()) {
      final w = (s['width'] as num?) ?? 0, h = (s['height'] as num?) ?? 0;
      if (w <= 1600 && h <= 1600) best = s;
    }
    return best;
  }

  static String _videoExt(String? mime) => switch (mime?.split(';').first.trim().toLowerCase()) {
        'video/quicktime' => 'mov',
        'video/webm' => 'webm',
        'video/x-matroska' => 'mkv',
        'video/x-msvideo' => 'avi',
        'video/3gpp' => '3gp',
        'image/gif' => 'gif',
        _ => 'mp4',
      };

  Future<String> _download(
    String fileId,
    Map<String, dynamic> m,
    String? ext, {
    String? name,
    int? fileSize,
    String? defaultExt,
  }) async {
    if (fileSize != null && fileSize > maxDownload) throw _FileTooLargeException(fileSize);
    final Map<String, dynamic> f;
    try {
      f = await _call('getFile', {'file_id': fileId}) as Map<String, dynamic>;
    } on TelegramException catch (e) {
      if (e.code == 400 && e.message.toLowerCase().contains('file is too big')) {
        throw _FileTooLargeException(fileSize);
      }
      rethrow;
    }
    final remoteSize = (f['file_size'] as num?)?.toInt();
    if (remoteSize != null && remoteSize > maxDownload) throw _FileTooLargeException(remoteSize);
    final path = f['file_path'] as String?;
    if (path == null || path.isEmpty) throw TelegramException(0, 'missing file_path');
    final r = await _client.get(Uri.parse('$api/file/bot${token()}/$path')).timeout(const Duration(minutes: 2));
    if (r.statusCode != 200) throw TelegramException(r.statusCode, 'download failed');
    final raw = (name != null && name.trim().isNotEmpty) ? name.trim() : path.split('/').last;
    var safe = raw.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    if (safe.isEmpty) safe = 'file';
    final stamp = DateTime.now().toIso8601String().substring(0, 19).replaceAll(':', '-');
    var file = '$dir/files/$stamp-${m['message_id']}-$safe';
    if (ext != null && !file.toLowerCase().endsWith('.$ext')) {
      file = '$file.$ext';
    } else if (defaultExt != null) {
      final dot = safe.lastIndexOf('.');
      if (dot <= 0 || dot == safe.length - 1) file = '$file.$defaultExt';
    }
    final folder = Directory('$dir/files');
    if (!await folder.exists()) {
      await folder.create(recursive: true);
      await Process.run('/bin/chmod', ['700', dir, folder.path]);
    }
    await File(file).create();
    await Process.run('/bin/chmod', ['600', file]);
    await File(file).writeAsBytes(r.bodyBytes, flush: true);
    return file;
  }

  /// Sends [markdown] to the user: as Telegram HTML, split under Telegram's 4096 characters, in
  /// plain text when Telegram rejects the formatting. Sends go out one after the other.
  Future<void> send(String markdown) => sendInteractive(markdown).then((_) {});

  /// Sends [markdown] with optional [replyMarkup] (e.g. `InlineKeyboardMarkup`) attached to the
  /// last chunk, marking the outgoing message as [proactive] or normal for the anti-spam guard.
  /// Returns the Telegram `message_id` of the last sent chunk, or null if not sent.
  Future<int?> sendInteractive(
    String markdown, {
    Map<String, dynamic>? replyMarkup,
    bool proactive = false,
  }) {
    final done = _sends.then((_) async {
      final chat = chatId();
      if (chat == null || !configured) return null;
      final chunks = TelegramFormat.chunks(markdown);
      if (chunks.isEmpty) return null;
      int? lastMessageId;
      for (var i = 0; i < chunks.length; i++) {
        final chunk = chunks[i];
        final isLast = i == chunks.length - 1;
        final html = TelegramFormat.toHtml(chunk);
        Object? res;
        try {
          if (html.length > TelegramFormat.maxLength) throw TelegramException(400, 'too long as HTML');
          res = await _call('sendMessage', {
            'chat_id': chat,
            'text': html,
            'parse_mode': 'HTML',
            'link_preview_options': {'is_disabled': true},
            if (isLast && replyMarkup != null) 'reply_markup': replyMarkup,
          });
        } on TelegramException catch (e) {
          if (e.code != 400) rethrow;
          debugPrint('telegram: sending as plain text ($e)');
          res = await _call('sendMessage', {
            'chat_id': chat,
            'text': chunk,
            if (isLast && replyMarkup != null) 'reply_markup': replyMarkup,
          });
        }
        if (res is Map) {
          lastMessageId = (res['message_id'] as num?)?.toInt() ?? lastMessageId;
        }
      }
      _setLastSentProactive(proactive);
      return lastMessageId;
    });
    _sends = done.then((_) {}, onError: (Object e) => debugPrint('telegram: send failed: ${_scrub('$e')}'));
    return done.catchError((Object _) => null);
  }

  /// Answers a Telegram `callback_query` (stops the button's loading spinner and optionally shows
  /// a toast or alert).
  Future<void> answerCallbackQuery(String callbackQueryId, {String? text, bool showAlert = false}) async {
    if (!configured) return;
    try {
      await _call('answerCallbackQuery', {
        'callback_query_id': callbackQueryId,
        if (text != null && text.isNotEmpty) 'text': text,
        if (showAlert) 'show_alert': true,
      });
    } catch (e) {
      debugPrint('telegram: answerCallbackQuery failed: ${_scrub('$e')}');
    }
  }

  /// Updates the inline keyboard of [messageId] in the user's private chat.
  Future<void> editMessageReplyMarkup(int messageId, {Map<String, dynamic>? replyMarkup}) async {
    final chat = chatId();
    if (chat == null || !configured) return;
    try {
      await _call('editMessageReplyMarkup', {
        'chat_id': chat,
        'message_id': messageId,
        'reply_markup': replyMarkup ?? const {'inline_keyboard': <Object>[]},
      });
    } catch (e) {
      debugPrint('telegram: editMessageReplyMarkup failed: ${_scrub('$e')}');
    }
  }

  /// Shows "typing…" in the chat for about five seconds.
  Future<void> typing() async {
    final chat = chatId();
    if (chat == null || !configured) return;
    try {
      await _call('sendChatAction', {'chat_id': chat, 'action': 'typing'});
    } catch (_) {}
  }

  /// The most a bot can download via getFile (Telegram's 20 MB limit).
  static const maxDownload = 20 * 1024 * 1024;

  /// The most a bot can upload (Telegram's limit for each file).
  static const maxUpload = 50 * 1000 * 1000;

  /// The most sendPhoto takes; larger images go as documents.
  static const maxPhoto = 10 * 1000 * 1000;

  /// The most files in one album (sendMediaGroup).
  static const maxAlbum = 10;

  static const maxCaption = 1024;

  static const _photoTypes = {'jpg', 'jpeg', 'png', 'webp', 'heic', 'heif'};

  /// Whether [path] goes as a photo (compressed, shown inline) rather than a document: [as] when
  /// given ("photo" or "document"), else by its extension; images over [maxPhoto] are documents.
  static bool sendsAsPhoto(String path, int size, {String? as}) {
    if (as == 'document' || size > maxPhoto) return false;
    return as == 'photo' || _photoTypes.contains(path.split('.').last.toLowerCase());
  }

  /// Sends [paths] to the user's chat: one file with sendPhoto or sendDocument, several as albums
  /// of up to [maxAlbum] (all documents if any of them is one, as Telegram asks). [caption] goes
  /// with the first file, or as a message after them when it is longer than [maxCaption]. A photo
  /// Telegram rejects (size, format) is sent again as a document. Returns what was sent, one line
  /// each; throws a [TelegramException] when something could not be sent.
  Future<List<String>> sendFiles(List<String> paths, {String? caption, String? as}) {
    final done = _sends.then((_) => _sendFiles(paths, caption: caption?.trim() ?? '', as: as));
    _sends = done.then((_) {}, onError: (Object e) => debugPrint('telegram: sending files failed: ${_scrub('$e')}'));
    return done;
  }

  Future<List<String>> _sendFiles(List<String> paths, {required String caption, String? as}) async {
    final chat = chatId();
    if (!configured) throw TelegramException(401, 'Telegram is not set up (no bot token saved)');
    if (chat == null) throw TelegramException(400, 'no Telegram chat yet: the user has to write to the bot first');
    if (paths.isEmpty) throw TelegramException(400, 'no file given');
    final files = <(File, bool)>[];
    for (final p in paths) {
      final f = File(p);
      if (!f.existsSync()) throw TelegramException(400, 'not found: $p');
      final size = f.lengthSync();
      if (size > maxUpload) {
        throw TelegramException(413, '$p is ${_mb(size)}; Telegram bots can send at most ${_mb(maxUpload)}');
      }
      if (size == 0) throw TelegramException(400, '$p is empty');
      files.add((f, sendsAsPhoto(p, size, as: as)));
    }
    final longCaption = caption.length > maxCaption;
    final sent = <String>[];
    final tmp = <Directory>[];
    try {
      for (var i = 0; i < files.length; i += maxAlbum) {
        final group = files.sublist(i, (i + maxAlbum).clamp(0, files.length));
        final cap = i == 0 && !longCaption ? caption : '';
        if (group.length == 1) {
          sent.add(await _sendOne(chat, group.single.$1, group.single.$2, cap, tmp));
        } else {
          sent.add(await _sendAlbum(chat, group, cap, tmp));
        }
      }
    } finally {
      for (final d in tmp) {
        if (d.existsSync()) d.deleteSync(recursive: true);
      }
    }
    if (longCaption) {
      await _call('sendMessage', {'chat_id': chat, 'text': caption});
      sent.add('the caption as a message (over $maxCaption characters)');
    }
    _setLastSentProactive(false);
    return sent;
  }

  static String _mb(int bytes) => '${(bytes / 1e6).toStringAsFixed(1)} MB';

  static String _name(File f) => f.path.split('/').last;

  /// HEIC as JPEG (Telegram does not show HEIC photos); other files as they are.
  static Future<File> _photoFile(File f, List<Directory> tmp) async {
    final ext = f.path.split('.').last.toLowerCase();
    if (ext != 'heic' && ext != 'heif') return f;
    final d = await Directory.systemTemp.createTemp('minerva-telegram');
    tmp.add(d);
    final name = _name(f);
    final out = '${d.path}/${name.substring(0, name.length - ext.length)}jpg';
    final r = await Process.run('/usr/bin/sips', ['-s', 'format', 'jpeg', f.path, '--out', out]);
    return r.exitCode == 0 && File(out).existsSync() ? File(out) : f;
  }

  Future<String> _sendOne(int chat, File f, bool photo, String caption, List<Directory> tmp) async {
    Future<void> send(String method, String field, File file) =>
        _upload(method, {'chat_id': '$chat', if (caption.isNotEmpty) 'caption': caption}, {field: file});
    if (photo) {
      try {
        await send('sendPhoto', 'photo', await _photoFile(f, tmp));
        return 'photo ${_name(f)}';
      } on TelegramException catch (e) {
        if (e.code != 400) rethrow;
        debugPrint('telegram: photo rejected, sending it as a document ($e)');
        await send('sendDocument', 'document', f);
        return 'document ${_name(f)} (Telegram rejected it as a photo: ${e.message})';
      }
    }
    await send('sendDocument', 'document', f);
    return 'document ${_name(f)}';
  }

  Future<String> _sendAlbum(int chat, List<(File, bool)> group, String caption, List<Directory> tmp) async {
    Future<void> send(bool photos) async {
      final files = <String, File>{};
      final media = <Map<String, dynamic>>[];
      for (final (f, _) in group) {
        final key = 'file${files.length}';
        files[key] = photos ? await _photoFile(f, tmp) : f;
        media.add({
          'type': photos ? 'photo' : 'document',
          'media': 'attach://$key',
          if (media.isEmpty && caption.isNotEmpty) 'caption': caption,
        });
      }
      await _upload('sendMediaGroup', {'chat_id': '$chat', 'media': jsonEncode(media)}, files);
    }

    String album(String kind) => '$kind album: ${group.map((g) => _name(g.$1)).join(', ')}';
    // Documents can only be grouped with documents.
    if (group.every((g) => g.$2)) {
      try {
        await send(true);
        return album('photo');
      } on TelegramException catch (e) {
        if (e.code != 400) rethrow;
        debugPrint('telegram: photo album rejected, sending it as documents ($e)');
        await send(false);
        return '${album('document')} (Telegram rejected it as photos: ${e.message})';
      }
    }
    await send(false);
    return album('document');
  }

  /// A multipart upload of [files] (field name to file) with [fields].
  Future<Object?> _upload(String method, Map<String, String> fields, Map<String, File> files) async {
    final t = token() ?? '';
    if (t.isEmpty) throw TelegramException(401, 'no token');
    final http.Response r;
    try {
      final req = http.MultipartRequest('POST', Uri.parse('$api/bot$t/$method'))..fields.addAll(fields);
      for (final MapEntry(key: field, value: f) in files.entries) {
        req.files.add(await http.MultipartFile.fromPath(field, f.path, filename: _name(f)));
      }
      r = await _client.send(req).then(http.Response.fromStream).timeout(const Duration(minutes: 5));
    } catch (e) {
      // Network errors can carry the URL, and so the token.
      throw TelegramException(0, _scrub('$e'));
    }
    return _result(r);
  }

  Future<Object?> _call(String method, Map<String, dynamic> params, {Duration timeout = const Duration(seconds: 30)}) async {
    final t = token() ?? '';
    if (t.isEmpty) throw TelegramException(401, 'no token');
    final http.Response r;
    try {
      r = await _client
          .post(Uri.parse('$api/bot$t/$method'), headers: {'content-type': 'application/json'}, body: jsonEncode(params))
          .timeout(timeout);
    } catch (e) {
      // Network errors can carry the URL, and so the token.
      throw TelegramException(0, _scrub('$e'));
    }
    return _result(r);
  }

  Object? _result(http.Response r) {
    Map<String, dynamic> j;
    try {
      j = jsonDecode(r.body) as Map<String, dynamic>;
    } catch (_) {
      throw TelegramException(r.statusCode, 'HTTP ${r.statusCode}');
    }
    if (j['ok'] != true) throw TelegramException((j['error_code'] as num?)?.toInt() ?? r.statusCode, '${j['description']}');
    return j['result'];
  }

  String _scrub(String s) {
    final t = token() ?? '';
    return t.isEmpty ? s : s.replaceAll(t, '<token>');
  }

  /// What the brain is told about Telegram (empty when it is off).
  String promptSection() {
    if (!configured) return '';
    return '''
Telegram (the written channel):
- "[telegram]" after the time means the user wrote to you on Telegram (typed, unless marked as a transcribed recording): they can't talk or listen now. Your reply is sent back to them on Telegram as text, not spoken, so the voice rules don't apply: write it (Markdown allowed: **bold**, *italic*, `code`, lists, links), as long as the answer needs, still to the point.
- A Telegram message that starts "(voice note transcribed…" or "(audio file transcribed…" is a recording the user sent, transcribed locally: read past likely recognition errors as you do with speech, and ask if something important is unclear. Your reply is still written.
- Don't use the display or Minerva's window for a Telegram message (the user is not at the Mac) unless they ask for it; put everything in the text. Don't ask for credentials with vault_request there: ask the user to type them in your vault_request form when they are back at the Mac or on the phone.
- A "[telegram]" in front of a worker report, routine, webhook or other event means the user is away from the Mac (they last wrote on Telegram, or Minerva's window is closed): your reply goes to Telegram as text too, written as above.
- "[telegram] [muted]" after the time means the Mac's sound is off (muted or at volume 0): the user can't hear you, so nothing is spoken and your reply to what follows (a worker report, routine, webhook, display action…) goes to Telegram as text, written as above. Keep working as usual; the display still works, but they may not be looking at it, so put what matters in the text. Nothing you sent is repeated when the sound comes back.
- To give the user a file or photo (one they ask for, a screenshot, something you made or downloaded), send it with telegram_send_file; also when they are at the Mac and ask for it on their phone. Say in your reply what you sent.''';
  }

  Future<void> close() async {
    _closed = true;
    if (!_wake.isCompleted) _wake.complete();
    _client.close();
  }

  @override
  void dispose() {
    unawaited(close());
    super.dispose();
  }
}

/// Markdown (as the brain writes it) to the HTML subset Telegram takes, and splitting.
abstract final class TelegramFormat {
  static const maxLength = 4096;

  /// Source chunks are kept under this, so the HTML (a bit longer) still fits [maxLength].
  static const chunkLength = 3500;

  static final _fence = RegExp(r'^\s*```');

  /// [text] in pieces of at most [max] characters, cut at blank lines, else at line ends, else
  /// anywhere. A code block cut in two is closed and reopened.
  static List<String> chunks(String text, {int max = chunkLength}) {
    text = text.trim();
    if (text.isEmpty) return const [];
    if (text.length <= max) return [text];
    final out = <String>[];
    final cur = StringBuffer();
    var inFence = false;
    var fenceOpen = '```';
    void flush() {
      var s = cur.toString().trimRight();
      cur.clear();
      if (inFence) {
        s = '$s\n```';
        cur.write(fenceOpen);
      }
      if (s.trim().isNotEmpty && s.trim() != '```') out.add(s);
    }

    final lines = text.split('\n');
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      // A single line longer than a chunk: cut it.
      while (line.length > max - 8) {
        if (cur.isNotEmpty) flush();
        cur.write(line.substring(0, max - 8));
        flush();
        line = line.substring(max - 8);
      }
      if (cur.length + line.length + 1 > max - 4) {
        flush();
      } else if (line.trim().isEmpty && cur.length > max * 3 ~/ 4 && !inFence) {
        // Near the limit: a paragraph break is a good place to cut.
        flush();
        continue;
      }
      if (cur.isNotEmpty) cur.write('\n');
      cur.write(line);
      if (_fence.hasMatch(line)) {
        inFence = !inFence;
        if (inFence) fenceOpen = line.trim();
      }
    }
    inFence = false;
    flush();
    return out;
  }

  static String _escape(String s) => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

  static final _inlineCode = RegExp(r'`([^`\n]+)`');
  static final _link = RegExp(r'\[([^\]\n]+)\]\((https?://[^\s)]+)\)');
  static final _bold = RegExp(r'\*\*(?=\S)(.+?)(?<=\S)\*\*|__(?=\S)(.+?)(?<=\S)__');
  static final _italic = RegExp(r'(?<![\w*])\*(?=[^\s*])([^*\n]+?)(?<=[^\s*])\*(?![\w*])|(?<!\w)_(?=[^\s_])([^_\n]+?)(?<=[^\s_])_(?!\w)');
  static final _strike = RegExp(r'~~(?=\S)(.+?)(?<=\S)~~');
  static final _heading = RegExp(r'^\s{0,3}#{1,6}\s+(.*?)\s*#*\s*$');
  static final _bullet = RegExp(r'^(\s*)[-*+]\s+');
  static final _quote = RegExp(r'^\s*>\s?');

  /// [markdown] as Telegram HTML: bold, italic, strikethrough, inline code, code blocks, links,
  /// headings (bold), bullets (•) and quotes; everything else is escaped text.
  static String toHtml(String markdown) {
    final out = <String>[];
    final code = StringBuffer();
    String? lang;
    var inFence = false;
    final quote = <String>[];
    void endQuote() {
      if (quote.isEmpty) return;
      out.add('<blockquote>${quote.join('\n')}</blockquote>');
      quote.clear();
    }

    for (final line in markdown.split('\n')) {
      if (_fence.hasMatch(line)) {
        if (!inFence) {
          endQuote();
          inFence = true;
          final l = line.trim().substring(3).trim();
          lang = RegExp(r'^[\w+-]+$').hasMatch(l) ? l : null;
          code.clear();
        } else {
          inFence = false;
          final body = _escape(code.toString().replaceFirst(RegExp(r'\n$'), ''));
          out.add(lang == null ? '<pre>$body</pre>' : '<pre><code class="language-$lang">$body</code></pre>');
        }
        continue;
      }
      if (inFence) {
        code.writeln(line);
        continue;
      }
      if (_quote.hasMatch(line)) {
        quote.add(_inline(line.replaceFirst(_quote, '')));
        continue;
      }
      endQuote();
      final h = _heading.firstMatch(line);
      if (h != null) {
        out.add('<b>${_inline(h[1]!)}</b>');
        continue;
      }
      final b = _bullet.firstMatch(line);
      if (b != null) {
        out.add('${b[1]}• ${_inline(line.substring(b.end))}');
        continue;
      }
      out.add(_inline(line));
    }
    endQuote();
    if (inFence) out.add('<pre>${_escape(code.toString().trimRight())}</pre>');
    return out.join('\n');
  }

  static String _inline(String s) {
    // Inline code and links first, kept out of the other rules.
    final kept = <String>[];
    String keep(String html) {
      kept.add(html);
      return '\u0000${kept.length - 1}\u0000';
    }

    s = s.replaceAllMapped(_inlineCode, (m) => keep('<code>${_escape(m[1]!)}</code>'));
    s = s.replaceAllMapped(_link, (m) {
      final url = _escape(m[2]!).replaceAll('"', '&quot;');
      return keep('<a href="$url">${_emphasis(_escape(m[1]!))}</a>');
    });
    s = _emphasis(_escape(s));
    return s.replaceAllMapped(RegExp('\u0000(\\d+)\u0000'), (m) => kept[int.parse(m[1]!)]);
  }

  static String _emphasis(String s) => s
      .replaceAllMapped(_bold, (m) => '<b>${m[1] ?? m[2]}</b>')
      .replaceAllMapped(_strike, (m) => '<s>${m[1]}</s>')
      .replaceAllMapped(_italic, (m) => '<i>${m[1] ?? m[2]}</i>');
}
