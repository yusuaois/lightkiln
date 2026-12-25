import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../screens/folder_import_screen.dart';
import '../../state/providers.dart';

/// 选照片导入：安卓先选文件夹、再在里面挑，别的平台直接选文件
Future<void> importPhotos(BuildContext context) async {
  // 选好时按钮那一块可能已经换掉了（来了联机的照片，或者手机转了方向），[context] 不能再用
  final container = ProviderScope.containerOf(context, listen: false);
  final List<String> paths;
  if (Platform.isAndroid) {
    paths = await openFolderImport(Navigator.of(context)) ?? const [];
  } else {
    final picked = await FilePicker.pickFiles();
    paths = [for (final file in picked?.files ?? const <PlatformFile>[]) ?file.path];
  }
  if (paths.isNotEmpty) container.read(shotsNotifierProvider.notifier).addFiles(paths);
}
