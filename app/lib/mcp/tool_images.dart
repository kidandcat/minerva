import 'package:flutter/services.dart';

/// Dart side of the `minerva/image` method channel (macos/Runner/ImageCodec.swift): the images
/// tool results carry, made small before a brain gets them.
class ToolImages {
  static const channelName = 'minerva/image';
  static const _channel = MethodChannel(channelName);

  /// JPEG quality: a third of a screenshot's PNG bytes, UI text still crisp.
  static const quality = 0.8;

  /// [png] as a JPEG of the same pixels (so x,y on it still mean the same), or null when it has
  /// transparency or cannot be encoded here (the PNG then goes as it is).
  static Future<Uint8List?> jpeg(Uint8List png) async {
    try {
      return await _channel.invokeMethod<Uint8List>('jpeg', {'data': png, 'quality': quality});
    } catch (_) {
      // No channel (tests, the phone) or a bad image: the PNG goes as it is.
      return null;
    }
  }
}
