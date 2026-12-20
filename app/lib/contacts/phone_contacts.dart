import 'dart:io';

import 'package:flutter/services.dart';

/// Reads contacts on demand from the Android phone (`minerva/contacts`, `PhoneContacts.kt`).
class PhoneContacts {
  PhoneContacts._();

  static const channelName = 'minerva/contacts';
  static const _channel = MethodChannel(channelName);

  /// Reading device contacts is supported on the Android phone app.
  static bool get supported => Platform.isAndroid;

  /// Searches the Android phone's contacts via `ContactsContract`.
  /// Throws a descriptive [String] when unsupported, permission is missing, or the read fails.
  static Future<Map<String, dynamic>> search({String query = '', int limit = 25}) async {
    if (!supported) {
      throw 'reading phone contacts is only supported on the Android app';
    }
    try {
      final result = await _channel.invokeMapMethod<String, Object?>('search', {
        'query': query,
        'limit': limit,
      });
      if (result == null) throw 'the phone returned no contacts response';
      return Map<String, dynamic>.from(result);
    } on MissingPluginException {
      throw 'the phone app does not support reading contacts yet; install the updated Android APK';
    } on PlatformException catch (e) {
      final msg = e.message?.trim();
      throw (msg != null && msg.isNotEmpty) ? msg : e.code;
    }
  }
}
