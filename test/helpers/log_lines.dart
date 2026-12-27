import 'dart:async';

import 'package:flutter/foundation.dart';

/// The lines that [action] logs in this isolate.
Future<List<String>> logLines(FutureOr<void> Function() action) async {
  final lines = <String>[], original = debugPrint;
  debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
  try {
    await action();
  } finally {
    debugPrint = original;
  }
  return lines;
}
