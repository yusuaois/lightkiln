import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xml/xml.dart';

import '../debug/debug_log_service.dart';
import 'crash_traces.dart';

const _channel = MethodChannel('lightkiln/exit_reasons');

/// How the last runs of the app ended, as recorded by the system (at most three, oldest first), in the form of log
/// entries.
///
/// The only trace of a crash outside of Dart. Needs Android 11, Windows or iOS; empty elsewhere. iOS tells nothing
/// about other ends, such as low memory.
Future<List<LogEntry>> recentExits() async {
  try {
    return switch (defaultTargetPlatform) {
      TargetPlatform.android => await _fromAndroid(),
      TargetPlatform.windows => await _fromWindows(),
      TargetPlatform.iOS => await _fromIos(),
      _ => const [],
    };
  } catch (e) {
    debugPrint('[Feedback] Cannot read the exit reasons: $e');
    return const [];
  }
}

Future<List<LogEntry>> _fromAndroid() async {
  final exits = await _channel.invokeListMethod<Map<Object?, Object?>>('recent') ?? const [];
  return [
    for (final exit in exits.reversed)
      LogEntry(DateTime.fromMillisecondsSinceEpoch(exit['time']! as int), _describe(exit)),
  ];
}

String _describe(Map<Object?, Object?> exit) {
  final reason = exit['reason']! as int;
  final status = exit['status'] as int? ?? 0;
  final importance = exit['importance'] as int? ?? 0;
  final memory = exit['rss'] as int? ?? 0;
  final description = (exit['description'] as String?)?.trim() ?? '';
  final trace = exit['trace'] as Uint8List?;
  return [
    [
      '[Exit] ${_reasons.elementAtOrNull(reason) ?? 'reason $reason'}',
      if (status != 0) 'status $status',
      if (importance > 0) importance <= _visible ? 'on the screen' : 'in the background',
      if (memory > 0) '${memory >> 10} MB used',
    ].join(', '),
    if (description.isNotEmpty) ': $description',
    if (trace != null)
      if (reason == _anr ? describeAnr(trace) : describeTombstone(trace) case final where?) '\n$where',
  ].join();
}

/// `RunningAppProcessInfo.IMPORTANCE_VISIBLE`. Smaller values are more important.
const _visible = 200;

/// `ApplicationExitInfo.REASON_ANR`.
const _anr = 6;

/// `ApplicationExitInfo.REASON_…`, starting at 0.
const _reasons = [
  'unknown',
  'exited by itself',
  // A normal exit also kills the process.
  'killed by a signal, or closed normally',
  'low memory',
  'crash',
  'native crash',
  'not responding',
  'failed to start',
  'permission changed',
  'used too many resources',
  'closed by the user',
  'user stopped',
  'dependency died',
  'other',
  'freezer',
  'package state changed',
  'package updated',
];

Future<List<LogEntry>> _fromIos() async {
  final reports = await _channel.invokeListMethod<Map<Object?, Object?>>('recent') ?? const [];
  return [
    for (final report in reports.reversed)
      for (final what in describeDiagnostics(report['report']! as String))
        LogEntry(DateTime.fromMillisecondsSinceEpoch(report['time']! as int), '[Exit] $what'),
  ];
}

/// From the application log, which every user may read. `wevtutil` is part of Windows.
Future<List<LogEntry>> _fromWindows() async {
  const providers = "Provider[@Name='Application Error' or @Name='Application Hang']";
  const lastWeek = 'TimeCreated[timediff(@SystemTime) <= 604800000]';
  final result = await Process.run('wevtutil', [
    'qe',
    'Application',
    '/q:*[System[$providers and $lastWeek]]',
    '/f:xml',
    '/rd:true',
    '/c:50',
    // Only names and numbers of programs are read, which are ASCII in every code page.
  ], stdoutEncoding: latin1).timeout(const Duration(seconds: 5));
  return parseWindowsEvents(result.stdout as String).take(3).toList().reversed.toList();
}

/// The crashes and hangs of the app and its camera helper in the output of `wevtutil`, in its order.
@visibleForTesting
Iterable<LogEntry> parseWindowsEvents(String xml) sync* {
  for (final event in XmlDocumentFragment.parse(xml).childElements) {
    final time = event.getElement('System')?.getElement('TimeCreated')?.getAttribute('SystemTime');
    final data = [...?event.getElement('EventData')?.childElements.map((e) => e.innerText)];
    final crash = event.getElement('System')?.getElement('EventID')?.innerText == '1000';
    if (time == null || data.length < (crash ? 8 : 2) || !data[0].toLowerCase().startsWith('lightkiln')) continue;
    // Program, version, build time; for a crash also the same of the module, exception code, offset in the module.
    final what = crash
        ? '[Exit] crash: exception ${data[6]} in ${data[3]} ${data[4]} at 0x${data[7]}'
        : '[Exit] not responding';
    yield LogEntry(DateTime.parse(time).toLocal(), '$what, ${data[0]} ${data[1]}');
  }
}
