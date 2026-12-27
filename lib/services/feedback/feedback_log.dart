import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../persistence/new_file.dart';
import '../../utils/documents_folder.dart';
import '../debug/debug_log_service.dart';
import '../debug/run_log.dart';
import 'exit_reasons.dart';
import 'feedback_report.dart';
import 'log_redactor.dart';
import 'system_errors.dart';

/// Log for a problem report: the app, the device and the settings now, then the latest lines, with how earlier runs ended
/// and errors that only the system has. Without personal data.
Future<String> collectFeedbackLog() async {
  final entries = [...await DebugLogService.instance.recent()];
  for (final entry in [...await recentExits(), ...await systemErrors()]) {
    final next = entries.indexWhere((e) => e.time.isAfter(entry.time));
    entries.insert(next < 0 ? entries.length : next, entry);
  }
  final about = (await RunLog.describe()).join('\n');
  final redactor = await LogRedactor.forThisDevice();
  return Isolate.run(() => '${redactor.apply(about)}\n\n${FeedbackReport.redactLog(entries, redactor)}');
}

/// Saves [text] as a txt file and returns where.
///
/// On a computer it goes to the downloads folder and [reveal] shows it. On a phone the system asks
/// where to save, and cancelling returns null.
Future<String?> saveFeedbackLog(String text, {Future<void> Function(String path) reveal = _reveal}) async {
  final now = DateTime.now();
  String two(int v) => '$v'.padLeft(2, '0');
  final name = 'lightkiln-log-${now.year}${two(now.month)}${two(now.day)}-${two(now.hour)}${two(now.minute)}';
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
  return into(await documentsFolder());
}

/// Shows the file in the system's file manager. A failure does not matter: the page tells where it
/// is.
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
