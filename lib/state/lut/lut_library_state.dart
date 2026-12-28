import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/lut_formats.dart';
import '../../services/lut/lut_library.dart';

class LutLibraryNotifier extends AsyncNotifier<List<LutEntry>> {
  @override
  Future<List<LutEntry>> build() => LutLibrary.listAll();

  /// Lets the user pick .cube files and imports them. Returns the imported entries and the number
  /// of failures.
  Future<({List<LutEntry> imported, int failed})> importFromFiles() async {
    final result = await FilePicker.pickFiles(
      dialogTitle: tr('importCube'),
      type: FileType.any,
      lockParentWindow: true,
    );
    return importAll([for (final file in result?.files ?? const <PlatformFile>[]) ?file.path]);
  }

  /// Imports LUT files. Unreadable ones do not stay in the library and count as failures.
  Future<({List<LutEntry> imported, int failed})> importAll(List<String> paths) async {
    final imported = <LutEntry>[];
    var failed = 0;
    for (final src in paths.where(LutFormats.isLut)) {
      try {
        imported.add(await LutLibrary.importFrom(src));
      } catch (e) {
        failed++;
        debugPrint('[LutLibrary] Import failed for $src: $e');
      }
    }

    if (imported.isEmpty) return (imported: imported, failed: failed);

    final current = await future;
    final next = [...current, ...imported]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    state = AsyncData(next);
    return (imported: imported, failed: failed);
  }

  Future<void> delete(LutEntry entry) async {
    try {
      await LutLibrary.delete(entry);
      final current = await future;
      state = AsyncData(
        current.where((e) => e.filePath != entry.filePath).toList(),
      );
    } finally {}
  }
}

final lutLibraryNotifierProvider =
    AsyncNotifierProvider<LutLibraryNotifier, List<LutEntry>>(
      LutLibraryNotifier.new,
    );
