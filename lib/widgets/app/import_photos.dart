import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../screens/folder_import_screen.dart';
import '../../services/permission/storage_permission_service.dart';
import '../../state/providers.dart';

/// 选照片导入：安卓先选文件夹、再在里面挑，别的平台直接选文件。有没导入的，说有几张、为什么
Future<void> importPhotos(BuildContext context) async {
  // 选好时按钮那一块可能已经换掉了（来了联机的照片，或者手机转了方向），[context] 不能再用
  final container = ProviderScope.containerOf(context, listen: false);
  final messenger = ScaffoldMessenger.of(context);
  final navigator = Navigator.of(context);
  final List<String> paths;
  if (Platform.isAndroid) {
    // RAW 按文件路径读
    if (!await StoragePermissionService.requestAllFilesAccess()) {
      messenger.showSnackBar(SnackBar(content: Text(tr('folderAccessNeeded'))));
      return;
    }
    paths = await openFolderImport(navigator, container.read(importModeProvider)) ?? const [];
  } else {
    final picked = await FilePicker.pickFiles();
    paths = [for (final file in picked?.files ?? const <PlatformFile>[]) ?file.path];
  }
  if (paths.isEmpty) return;
  final skips = importSkips(
    paths,
    container.read(importModeProvider),
    listed: {for (final shot in container.read(shotsNotifierProvider)) shot.path},
  );
  container.read(shotsNotifierProvider.notifier).addFiles(paths);
  if (skips.isEmpty) return;
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        [
          for (final why in ImportSkip.values)
            if (skips[why] case final n?)
              switch (why) {
                ImportSkip.rawTwin => tr('importSkippedTwins', args: ['$n']),
                ImportSkip.notRaw => tr('importSkippedNotRaw', args: ['$n']),
                ImportSkip.unsupported => tr('importSkippedUnsupported', args: ['$n']),
              },
        ].join('\n'),
      ),
    ),
  );
}
