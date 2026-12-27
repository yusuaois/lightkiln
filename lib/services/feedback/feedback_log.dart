import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../persistence/new_file.dart';
import '../debug/debug_log_service.dart';
import 'exit_reasons.dart';
import 'feedback_report.dart';
import 'log_redactor.dart';

/// 反馈里附上的日志：最近的几行，和应用前几次是怎么结束的；去掉个人信息
Future<String> collectFeedbackLog() async {
  final entries = [...await DebugLogService.instance.recent()];
  for (final exit in await recentExits()) {
    final next = entries.indexWhere((e) => e.time.isAfter(exit.time));
    entries.insert(next < 0 ? entries.length : next, exit);
  }
  final redactor = await LogRedactor.forThisDevice();
  return Isolate.run(() => FeedbackReport.redactLog(entries, redactor));
}

/// 把 [text] 存成一个 txt，回存到了哪里。电脑上存进「下载」，再用 [reveal] 指给用户看；手机上用系统的保存框，
/// 用户取消时回 null
Future<String?> saveFeedbackLog(String text, {Future<void> Function(String path) reveal = _reveal}) async {
  final now = DateTime.now();
  String two(int v) => '$v'.padLeft(2, '0');
  final name = 'e4pix-log-${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
  switch (defaultTargetPlatform) {
    case TargetPlatform.windows || TargetPlatform.linux || TargetPlatform.macOS:
      final path = await _saveToDownloads(name, text);
      await reveal(path);
      return path;
    default:
      return FilePicker.saveFile(fileName: '$name.txt', bytes: utf8.encode(text));
  }
}

Future<String> _saveToDownloads(String name, String text) async {
  Future<String> into(Directory dir) async {
    final file = await NewFile.create(
      dir: dir.path,
      base: name,
      extension: 'txt',
      write: (file) => file.writeAsString(text),
    );
    return file.path;
  }

  try {
    if (await getDownloadsDirectory() case final downloads?) return await into(downloads);
  } catch (e) {
    debugPrint('[Feedback] Cannot save to Downloads: $e');
  }
  return into(await getApplicationDocumentsDirectory());
}

/// 在系统的文件夹窗口里指给用户看。打不开也没有关系：页面上写着存到了哪里
Future<void> _reveal(String path) async {
  try {
    switch (defaultTargetPlatform) {
      case TargetPlatform.windows:
        await Process.start('explorer.exe', ['/select,', path], mode: ProcessStartMode.detached);
      case TargetPlatform.macOS:
        await Process.start('open', ['-R', path], mode: ProcessStartMode.detached);
      default:
        await launchUrl(Uri.directory(p.dirname(path)));
    }
  } catch (e) {
    debugPrint('[Feedback] Cannot open the folder: $e');
  }
}
