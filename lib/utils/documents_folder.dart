import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// The user's documents folder. On a Linux desktop without one, which lacks `xdg-user-dir`, the
/// data folder of the app.
///
/// Elsewhere a missing folder throws: the presets of the user are in it, and it may only be away
/// for now, such as a drive that isn't connected.
Future<Directory> documentsFolder() async {
  try {
    return await getApplicationDocumentsDirectory();
  } on MissingPlatformDirectoryException {
    if (defaultTargetPlatform != TargetPlatform.linux) rethrow;
    return getApplicationSupportDirectory();
  }
}
