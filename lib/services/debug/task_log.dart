import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../utils/monotonic.dart';
import 'error_log.dart';
import 'run_log.dart';

/// Logs a long task that has several stages: its start, how it ended with the time of each stage, and a reminder while
/// a stage goes on for long.
///
/// End it with [done], [cancelled] or [failed].
class TaskLog {
  /// [task] is the tag and what it works on, such as `[Export] "a.nef"`.
  TaskLog(this.task, String facts) {
    debugPrint('$task started: $facts, ${memoryNow()}');
  }

  final String task;

  /// How far the stage is, such as `2 of 8 blocks`. In the last stage, the result.
  String? detail;

  final _started = monotonicNow();
  final _times = <String>[];
  String? _stage;
  Duration _since = Duration.zero;
  Timer? _reminder;

  /// Begins the next stage. Does nothing when it is the current one.
  void stage(String name) {
    if (name == _stage) return;
    _endStage();
    _stage = name;
    _since = monotonicNow();
    _remind(const Duration(seconds: 10));
  }

  /// The time between two reminders doubles.
  void _remind(Duration wait) => _reminder = Timer(wait, () {
    debugPrint('$task still in $_stage after ${_seconds(_since)}${_detail()}, ${memoryNow()}');
    _remind(wait * 2);
  });

  void _endStage() {
    _reminder?.cancel();
    if (_stage case final stage?) _times.add('$stage ${(monotonicNow() - _since).inMilliseconds} ms');
    detail = null;
  }

  void done() {
    final result = _detail();
    _endStage();
    debugPrint('$task done in ${_seconds(_started)}${_stages()}$result');
  }

  void cancelled() => _stop('cancelled');

  void failed(Object error, [StackTrace stack = StackTrace.empty]) =>
      _stop('failed', ': ${describeError(error, stack)}');

  void _stop(String how, [String why = '']) {
    final where = _stage == null ? '' : ' in $_stage${_detail()}';
    _endStage();
    debugPrint('$task $how$where after ${_seconds(_started)}${_stages()}, ${memoryNow()}$why');
  }

  String _detail() => detail == null ? '' : ', $detail';

  String _stages() => _times.isEmpty ? '' : ' (${_times.join(', ')})';

  static String _seconds(Duration since) =>
      '${((monotonicNow() - since).inMilliseconds / 1000).toStringAsFixed(1)} s';
}
