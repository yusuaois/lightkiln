import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('lightkiln/photo_saver');

/// Adds exported photos to the photo library of iOS. Elsewhere the gallery of the system shows the photos of all
/// folders.
abstract final class PhotoSaver {
  static bool get supported => defaultTargetPlatform == TargetPlatform.iOS;

  /// Whether the app may add photos. Asks the user the first time.
  static Future<bool> access() async => await _channel.invokeMethod<bool>('access') ?? false;

  /// Adds the file that [write] puts into the given folder, under its name. The file itself is gone afterwards.
  static Future<void> add(Future<File> Function(String folder) write) async {
    final folder = await Directory.systemTemp.createTemp('lightkiln_export_');
    try {
      await _channel.invokeMethod<void>('add', (await write(folder.path)).path);
    } finally {
      await folder.delete(recursive: true);
    }
  }
}
