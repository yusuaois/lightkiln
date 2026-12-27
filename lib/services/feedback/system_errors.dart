import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../debug/debug_log_service.dart';

/// Errors in the log of Android from the engine, plugins and the system's side of the app, also of earlier runs as far
/// as it goes back. An app sees only its own lines there. Empty elsewhere.
Future<List<LogEntry>> systemErrors() async {
  if (defaultTargetPlatform != TargetPlatform.android) return const [];
  try {
    final result = await Process.run('logcat', [
      '-d',
      '-b',
      'main,crash',
      '-v',
      'epoch',
      '*:E',
    ], stdoutEncoding: const Utf8Codec(allowMalformed: true)).timeout(const Duration(seconds: 5));
    return parseLogcat(result.stdout as String);
  } catch (e) {
    debugPrint('[Feedback] Cannot read the system log: $e');
    return const [];
  }
}

/// The last entries in the output of `logcat -v epoch`, of the same message only the first three. A message of several
/// lines comes as one line each with the same start.
@visibleForTesting
List<LogEntry> parseLogcat(String text) {
  final entries = <LogEntry>[];
  String? last;
  for (final line in const LineSplitter().convert(text)) {
    final match = _line.firstMatch(line);
    if (match == null) continue;
    final [start!, seconds!, milliseconds!, level!, tag!, message!] = match.groups([1, 2, 3, 4, 5, 6]);
    final time = DateTime.fromMillisecondsSinceEpoch(int.parse(seconds) * 1000 + int.parse(milliseconds));
    if (start == last) {
      entries.last = LogEntry(entries.last.time, '${entries.last.message}\n$message');
      continue;
    }
    last = start;
    entries.add(LogEntry(time, '[Logcat] $level/$tag: $message'));
  }
  final counts = <String, int>{};
  entries.retainWhere((entry) => counts.update(entry.message, (count) => count + 1, ifAbsent: () => 1) <= 3);
  return entries.sublist(max(0, entries.length - 100));
}

/// Time, process, thread, level and tag; then the message.
final _line = RegExp(r'^(\s*(\d+)\.(\d{3})\s+\d+\s+\d+\s+([A-Z])\s+(.*?)\s*): (.*)$');
