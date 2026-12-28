import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../../core/constants/raw_formats.dart';

/// The index that Android keeps of all photos (`PhotoLibrary.kt`).
abstract final class MediaStore {
  static const _channel = MethodChannel('lightkiln/photos');

  /// All images, newest first, also those that the app cannot open.
  static Future<MediaColumns> list() async {
    final columns = await _channel.invokeMapMethod<String, Object>('list', {'raw': RawFormats.extensions.toList()});
    return MediaColumns(columns!);
  }

  /// The small JPEG that Android keeps of a photo. Null when it cannot make one, and before Android 10.
  static Future<Uint8List?> thumbnail(int id, int size) async {
    try {
      return await _channel.invokeMethod<Uint8List>('thumbnail', {'id': id, 'size': size});
    } on PlatformException {
      return null;
    }
  }
}

/// The index in columns. Take a long one apart in an isolate.
extension type MediaColumns(Map<String, Object> _columns) {
  /// Real paths, not the copies that the photo picker of the system hands over.
  List<String> get paths => switch (_columns['paths']! as String) {
    '' => const [],
    final all => all.split('\u0000'),
  };

  Int64List get ids => _columns['ids']! as Int64List;

  /// When the photo was taken, or else when the file was changed, in milliseconds since 1970.
  Int64List get times => _columns['times']! as Int64List;

  /// Size of the upright photo, 0 when unknown.
  Int32List get widths => _columns['widths']! as Int32List;
  Int32List get heights => _columns['heights']! as Int32List;
}
