// Lines about the run: what the log comes from, how the last run ended, the window and the background.
import 'dart:io';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/services/debug/debug_log_service.dart';
import 'package:lightkiln/services/debug/run_log.dart';

import '../helpers/log_lines.dart';
import '../helpers/temp_dir.dart';

class _Bars implements ViewPadding {
  @override
  final double top, bottom;
  @override
  double get left => 0;
  @override
  double get right => 0;
  const _Bars({this.top = 0, this.bottom = 0});
}

class _Damaged {
  @override
  String toString() => throw StateError('damaged');
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  group('how the last run ended', () {
    const crashed = '[App] the last run did not close: it crashed, was killed, or is still open';
    const away = '[App] in the background, 300 MB used', back = '[App] in the foreground';
    for (final (what, last, expected) in [
      ('no earlier run', <String>[], null),
      ('a log from before these lines', ['[Notification] Initialized'], null),
      ('closed', ['[App] started', '[Photo] opened', '[App] closed'], null),
      ('closed, then the system hid the window', ['[App] started', '[App] closed', away], null),
      ('logging was switched off', ['[App] started', '[Log] switched off'], null),
      ('the log just stops', ['[App] started', '[Photo] opening'], crashed),
      ('it stops after a visit to the background', ['[App] started', away, back, '[Photo] opening'], crashed),
      ('it stops in the background', ['[App] started', away, '[Export] saved'], '[App] the last run ended in the background'),
      ('logging was switched on during that run', ['[App] started', '[App] closed', '[Log] switched on', '[Photo] opening'], crashed),
      ('an earlier run crashed, the last one closed', ['[App] started', '[App] started', '[App] closed'], null),
    ]) {
      test(what, () {
        final entries = [for (final m in [...last, '[App] started', '[Settings] loaded']) LogEntry(DateTime(2026), m)];
        expect(RunLog.howLastRunEnded(entries), expected);
      });
    }
  });

  test('settings: switches, numbers and choices are logged, text that the user entered is not', () async {
    SharedPreferences.setMockInitialValues({
      'stylus_mode': true,
      'export_jpeg_quality': 92,
      'pressure_gamma': 1.5,
      'export_format': 'tiff',
      'locale': 'zh_CN',
      'ai_key_openai': 'sk-very-secret',
      'ai_endpoint_custom': 'http://bob-home.net',
      'ai_model_custom': 'bobs-model',
      'export_folder': '/home/bob/out',
      'feedback_draft': 'my photo of Alice',
      'keybindings_v1': '{}',
    });
    final [app, settings] = await RunLog.describe();
    expect(settings, '[App] settings: export_format=tiff, export_jpeg_quality=92, locale=zh_CN, pressure_gamma=1.5, stylus_mode=true');
    expect(app, matches(r'^\[App\] app: .*, os: .*, renderer: (Impeller|Skia), .*cpus: \d+, .*\d+ MB used'));
  });

  test('settings that cannot be read do not prevent a report', () async {
    SharedPreferences.setMockInitialValues({'locale': _Damaged()});
    final [app, settings] = await RunLog.describe();
    expect(app, startsWith('[App] app: '));
    expect(settings, '[App] settings: unknown: Bad state: damaged');
  });

  test('once the interface runs, the open photo is part of it', () async {
    SharedPreferences.setMockInitialValues({});
    RunLog.openPhoto = () => 'open: "a.nef", 6064x4040, edits: exposure 0.50; 3 photos in the list';
    addTearDown(() => RunLog.openPhoto = null);
    expect((await RunLog.describe()).last, '[App] open: "a.nef", 6064x4040, edits: exposure 0.50; 3 photos in the list');
    RunLog.openPhoto = () => null;
    expect(await RunLog.describe(), hasLength(2));
    RunLog.openPhoto = () => throw StateError('no list');
    expect((await RunLog.describe()).last, '[App] open photo unknown: Bad state: no list');
  });

  test('the size of the window is logged once it stays the same, with the system bars', () async {
    const phone = Size(1080, 2340);
    expect(
      RunLog.describeWindow(phone, 2.75, const _Bars(top: 90, bottom: 60.4)),
      '[Window] 1080x2340 at 2.75, portrait, system bars: top 90, bottom 60',
    );
    expect(RunLog.describeWindow(phone.flipped, 2.75, const _Bars()), '[Window] 2340x1080 at 2.75, landscape, system bars: none');

    final view = binding.platformDispatcher.implicitView!;
    addTearDown(view.reset);
    final log = RunLog();
    final lines = await logLines(() async {
      for (final width in [900.0, 1000.0, 1100.0]) {
        view.physicalSize = Size(width, 700);
        log.didChangeMetrics();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 600));
      // Nothing changed, as when the keyboard opens.
      log.didChangeMetrics();
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });
    expect(lines, [startsWith('[Window] 1100x700 at')]);
  });

  test('going to the background and back is logged once each', () async {
    final log = RunLog();
    final lines = await logLines(() async {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        log.didChangeAppLifecycleState(state);
      }
      log.didHaveMemoryPressure();
    });
    expect(lines, [
      matches(r'^\[App\] in the background, \d+ MB used'),
      '[App] in the foreground',
      matches(r'^\[App\] the system is low on memory: \d+ MB used'),
    ]);
  });

  test('switching logging on starts the file with what it comes from, and switching it off ends it', () async {
    final dir = Directory.systemTemp.createTempSync('lightkiln_run_log_');
    addTearDown(() => deleteTempDir(dir));
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => dir.path,
    );
    SharedPreferences.setMockInitialValues({});
    final log = DebugLogService.instance;
    await log.ensureLoaded();
    final original = debugPrint;
    debugPrint = (message, {wrapWidth}) => log.add(message!);
    addTearDown(() => debugPrint = original);

    RunLog.enable(true);
    RunLog.enable(true);
    while (!log.entries.last.message.startsWith('[App] settings: ')) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    RunLog.enable(false);
    debugPrint('[Photo] opened');
    final file = File(p.join(dir.path, 'Lightkiln', 'debug_log.txt'));
    final lines = [for (final line in file.readAsLinesSync()) line.substring(line.indexOf('] ') + 2)];
    expect(lines.where((line) => !line.startsWith('[SystemInfo]')), [
      '[Log] switched on',
      startsWith('[App] app: '),
      '[App] settings: debug_log_enabled=true',
      '[Log] switched off',
    ]);
  });
}
