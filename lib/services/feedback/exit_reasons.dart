import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../debug/debug_log_service.dart';

const _channel = MethodChannel('lightkiln/exit_reasons');

/// How the last runs of the app ended (at most three, oldest first), in the form of log entries.
///
/// The only trace of a crash when debug logging was off. Needs Android 11; empty elsewhere.
Future<List<LogEntry>> recentExits() async {
  if (defaultTargetPlatform != TargetPlatform.android) return const [];
  try {
    final exits = await _channel.invokeListMethod<Map<Object?, Object?>>('recent') ?? const [];
    return [
      for (final exit in exits.reversed)
        LogEntry(DateTime.fromMillisecondsSinceEpoch(exit['time']! as int), _describe(exit)),
    ];
  } catch (e) {
    debugPrint('[Feedback] Cannot read the exit reasons: $e');
    return const [];
  }
}

String _describe(Map<Object?, Object?> exit) {
  final reason = exit['reason']! as int;
  final description = (exit['description'] as String?)?.trim() ?? '';
  return [
    '[Exit] ${_reasons.elementAtOrNull(reason) ?? 'reason $reason'}',
    if (description.isNotEmpty) description,
  ].join(': ');
}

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
