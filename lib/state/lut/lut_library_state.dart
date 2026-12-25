import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/lut_formats.dart';
import '../../services/lut/lut_library.dart';

class LutLibraryNotifier extends AsyncNotifier<List<LutEntry>> {
  @override
  Future<List<LutEntry>> build() => LutLibrary.listAll();

  /// 弹文件选择对话框，支持多选 .cube 文件导入
  /// 返回导入了的条目，和没有导入成的个数
  Future<({List<LutEntry> imported, int failed})> importFromFiles() async {
    final result = await FilePicker.pickFiles(type: FileType.any);
    return importAll([for (final file in result?.files ?? const <PlatformFile>[]) ?file.path]);
  }

  /// 把 [paths] 里的 LUT 文件导入库。读不出的不留在库里，算没有导入成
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
