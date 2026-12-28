import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('lightkiln/screen_lock');

int _running = 0;

/// Runs [work] and keeps the screen on until it ends. Only on iOS, which stops the GPU when it locks the screen.
Future<T> keepAwake<T>(Future<T> Function() work) async {
  if (defaultTargetPlatform != TargetPlatform.iOS) return work();
  if (_running++ == 0) unawaited(_keepOn(true));
  try {
    return await work();
  } finally {
    if (--_running == 0) unawaited(_keepOn(false));
  }
}

Future<void> _keepOn(bool on) async {
  try {
    await _channel.invokeMethod<void>('keepOn', on);
  } catch (e) {
    debugPrint('[App] cannot keep the screen on: $e');
  }
}
