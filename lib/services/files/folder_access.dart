import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

const _channel = MethodChannel('lightkiln/folders');

/// Asks the user for a folder, with [title] on the dialog. Returns null when cancelled.
///
/// On iOS the app can only use folders that were picked here, and later only through [reopenFolder]
/// (FolderAccess.swift). file_picker gives a path there that cannot be read.
Future<String?> pickFolder({required String title, String? initial}) =>
    defaultTargetPlatform == TargetPlatform.iOS
    ? _channel.invokeMethod<String>('pick', initial)
    : FilePicker.getDirectoryPath(dialogTitle: title, initialDirectory: initial, lockParentWindow: true);

/// Opens a folder that was picked in an earlier run. Returns its path, which can be a new one on iOS, or null when the
/// folder is gone.
Future<String?> reopenFolder(String path) async {
  if (defaultTargetPlatform == TargetPlatform.iOS) return _channel.invokeMethod<String>('open', path);
  return await Directory(path).exists() ? path : null;
}

/// A file or folder as the user knows it: its path, on iOS the name, because the rest says only which app it belongs to.
String shownPath(String path) {
  if (defaultTargetPlatform != TargetPlatform.iOS) return path;
  final name = p.basename(path);
  // The folder of this app has another name in the Files app.
  return name == 'Documents' && path.contains('/Data/Application/') ? 'Lightkiln' : name;
}
