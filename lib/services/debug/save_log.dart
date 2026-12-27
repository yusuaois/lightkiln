import 'package:flutter/foundation.dart';

import '../../core/document/document.dart';
import '../../utils/monotonic.dart';
import 'document_facts.dart';
import 'file_facts.dart';

/// Logs which photos were saved with which edits, without a line for each of the many saves while a photo is edited.
class SaveLog {
  /// While one photo is edited, time from one report to the next.
  static const interval = Duration(seconds: 30);

  /// Photos that were saved since the last report, how often, and what was saved last.
  final _saves = <String, (int, EditDocument?)>{};
  Duration? _last;

  /// [document] is null when the file was deleted because nothing is left to save.
  void add(String path, EditDocument? document) {
    final (count, _) = _saves[path] ?? (0, null);
    _saves[path] = (count + 1, document);
  }

  /// Reports the saves unless the last report was a short time ago. With [now], always, and the next one is not held
  /// back.
  void report({bool now = false}) {
    final time = monotonicNow(), last = _last;
    if (now) _last = null;
    if (_saves.isEmpty || !now && last != null && time - last < interval) return;
    if (!now) _last = time;
    if (_saves.length > 3) {
      debugPrint('[Sidecar] saved ${_saves.length} photos');
    } else {
      for (final MapEntry(key: path, value: (count, document)) in _saves.entries) {
        debugPrint(
          '[Sidecar] saved ${logName(path)}${count == 1 ? '' : ' $count times'}: '
          '${document == null ? 'nothing left, file deleted' : describeEdits(document)}',
        );
      }
    }
    _saves.clear();
  }
}
