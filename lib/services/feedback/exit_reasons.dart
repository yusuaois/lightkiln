import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../debug/debug_log_service.dart';

const _channel = MethodChannel('e4pix/exit_reasons');

/// 应用前几次是怎么结束的（最多三次，早的在前），写成日志的样子。没有开调试日志的人闪退过，只有这里看得出来。
/// 安卓 11 起才有，别的回空的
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

/// `ApplicationExitInfo.REASON_…`，从 0 起
const _reasons = [
  'unknown',
  'exited by itself',
  // 正常退出时应用自己结束进程，也是这一种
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
