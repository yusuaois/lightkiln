import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// `Lightkiln` in the user's documents folder, created when missing. On a Linux desktop without a
/// documents folder, which lacks `xdg-user-dir`, the data folder of the app. On iOS the documents
/// folder itself: it belongs to the app, and the Files app shows it as Lightkiln.
///
/// Elsewhere a missing documents folder throws: the presets of the user are in it, and it may only
/// be away for now, such as a drive that isn't connected.
Future<Directory> documentsFolder() async {
  final Directory documents;
  try {
    documents = await getApplicationDocumentsDirectory();
  } on MissingPlatformDirectoryException {
    if (defaultTargetPlatform != TargetPlatform.linux) rethrow;
    return getApplicationSupportDirectory();
  }
  if (defaultTargetPlatform == TargetPlatform.iOS) return documents;
  return Directory(p.join(documents.path, 'Lightkiln')).create(recursive: true);
}
