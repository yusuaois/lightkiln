import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Copies [text] to the clipboard. False when that fails: on Windows only one program at a time can
/// open it, and remote desktops and clipboard managers do so after each change.
Future<bool> copyText(String text) async {
  try {
    await Clipboard.setData(ClipboardData(text: text));
    return true;
  } on PlatformException catch (e) {
    debugPrint('[Clipboard] cannot copy: $e');
    return false;
  }
}
