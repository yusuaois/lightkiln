import 'dart:async';
import 'dart:io';
import 'dart:ui' show ViewPadding;

import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../utils/system_memory.dart';
import '../app/system_info.dart';
import 'debug_log_service.dart';
import 'slow_log.dart';

/// Logs the run itself: its start with version, device and changed settings, how the run before ended, the background,
/// the window, low memory, slow frames, and its end.
///
/// A crash leaves no line. The next start recognizes it by the missing end.
class RunLog with WidgetsBindingObserver {
  @visibleForTesting
  RunLog();

  static const _started = '[App] started';
  static const _closed = '[App] closed';
  static const _background = '[App] in the background';
  static const _foreground = '[App] in the foreground';
  static const _on = '[Log] switched on', _off = '[Log] switched off';

  /// Call it before anything else that logs.
  static void start() {
    debugPrint(_started);
    WidgetsBinding.instance
      ..addObserver(RunLog()..didChangeMetrics())
      ..addTimingsCallback(SlowFrames().add);
  }

  /// Call it once the log of earlier runs has been read.
  static void loaded() {
    final log = DebugLogService.instance;
    if (howLastRunEnded(log.entries) case final line?) debugPrint(line);
    if (log.enabled) unawaited(_describe());
  }

  /// The app is about to exit.
  static void close() => debugPrint(_closed);

  /// Switches logging on or off for the user.
  static void enable(bool value) {
    final log = DebugLogService.instance;
    if (log.enabled == value) return;
    if (!value) debugPrint(_off);
    log.enabled = value;
    if (!value) return;
    debugPrint(_on);
    unawaited(_describe());
  }

  static Future<void> _describe() async => (await describe()).forEach(debugPrint);

  /// Tells which photo is open, if any. Not set until the interface starts.
  static String? Function()? openPhoto;

  /// What a log comes from: the app and the device, the settings that the user has changed, and the open photo.
  ///
  /// What cannot be read is reported as unknown, so that a report can always be written.
  static Future<List<String>> describe() async {
    final info = (await SystemInfo.collect()).toMap();
    return [
      '[App] ${[for (final MapEntry(:key, :value) in info.entries) '$key: $value'].join(', ')}, ${memoryNow()}',
      '[App] settings: ${await _settings()}',
      if (_openPhoto() case final photo?) '[App] $photo',
    ];
  }

  static String? _openPhoto() {
    try {
      return openPhoto?.call();
    } catch (e) {
      return 'open photo unknown: $e';
    }
  }

  /// Leaves out all text that the user entered, such as folders and keys.
  static Future<String> _settings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return [
        for (final key in prefs.getKeys().toList()..sort())
          if (prefs.get(key) case final value? when value is bool || value is num || _choices.contains(key))
            '$key=$value',
      ].join(', ');
    } catch (e) {
      return 'unknown: $e';
    }
  }

  /// Settings that store the name of a choice.
  static const _choices = {
    'ai_provider',
    'export_format',
    'icon_style',
    'import_mode',
    'locale',
    'preview_quality',
    'raw_merge_deghost',
  };

  /// Null when the last run in [entries] closed as usual, or when there is none before this one.
  @visibleForTesting
  static String? howLastRunEnded(List<LogEntry> entries) {
    final messages = [for (final entry in entries) entry.message];
    final now = messages.lastIndexOf(_started);
    final begin = now < 1 ? -1 : messages.lastIndexWhere((m) => m == _started || m == _on, now - 1);
    if (begin < 0) return null;
    final last = messages.sublist(begin, now);
    if (last.contains(_closed) || last.contains(_off)) return null;
    final hidden = last.lastIndexWhere((m) => m.startsWith(_background)) > last.lastIndexOf(_foreground);
    return hidden
        ? '[App] the last run ended in the background'
        : '[App] the last run did not close: it crashed, was killed, or is still open';
  }

  bool _hidden = false;
  Timer? _resizing;
  String? _window;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final hidden = state != AppLifecycleState.resumed && state != AppLifecycleState.inactive;
    if (hidden == _hidden) return;
    _hidden = hidden;
    debugPrint(hidden ? '$_background, ${memoryNow()}' : _foreground);
  }

  @override
  void didHaveMemoryPressure() => debugPrint('[App] the system is low on memory: ${memoryNow()}');

  /// Logs the size of the window once it has stayed the same for a while: resizing and turning the device change it in
  /// many steps.
  @override
  void didChangeMetrics() {
    _resizing?.cancel();
    _resizing = Timer(const Duration(milliseconds: 500), () {
      final view = WidgetsBinding.instance.platformDispatcher.implicitView;
      if (view == null) return;
      final line = describeWindow(view.physicalSize, view.devicePixelRatio, view.viewPadding);
      if (line != _window) debugPrint(_window = line);
    });
  }

  /// [bars] are the space taken by the status bar, the navigation bar and cutouts, 0 when hidden.
  @visibleForTesting
  static String describeWindow(Size size, double scale, ViewPadding bars) {
    final sides = {'left': bars.left, 'top': bars.top, 'right': bars.right, 'bottom': bars.bottom};
    final shown = [
      for (final MapEntry(:key, :value) in sides.entries)
        if (value > 0) '$key ${value.round()}',
    ];
    return '[Window] ${size.width.round()}x${size.height.round()} at ${scale.toStringAsFixed(2)}, '
        '${size.width > size.height ? 'landscape' : 'portrait'}, '
        'system bars: ${shown.isEmpty ? 'none' : shown.join(', ')}';
  }
}

/// `812 MB used, 3105 MB free`: the memory of this process, and what the system can still give.
String memoryNow() {
  final free = SystemMemory.availableBytes();
  return '${ProcessInfo.currentRss >> 20} MB used${free == null ? '' : ', ${free >> 20} MB free'}';
}
