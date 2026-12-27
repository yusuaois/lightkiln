// The log saved from the log page: the same as for a problem report, as text or JSON.
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/screens/debug_log_screen.dart';
import 'package:lightkiln/services/debug/debug_log_service.dart';

import '../helpers/temp_dir.dart';
import '../helpers/translations.dart';

class _Picker extends FilePickerPlatform {
  _Picker(this.folder);
  final String folder;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    bool lockParentWindow = false,
    String? initialDirectory,
    AndroidSAFOptions? androidSafOptions,
  }) async => folder;
}

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  final log = DebugLogService.instance;
  late Directory dir, out;

  setUp(() async {
    loadTranslations('en-US');
    SharedPreferences.setMockInitialValues({'stylus_mode': true});
    dir = Directory.systemTemp.createTempSync('lightkiln_log_export_');
    addTearDown(() => deleteTempDir(dir));
    out = Directory(p.join(dir.path, 'out'))..createSync();
    final picker = FilePickerPlatform.instance, paths = PathProviderPlatform.instance;
    FilePickerPlatform.instance = _Picker(out.path);
    PathProviderPlatform.instance = _Paths(dir.path);
    addTearDown(() {
      FilePickerPlatform.instance = picker;
      PathProviderPlatform.instance = paths;
    });
    await log.clear();
    log.add('[Photo] opening "a b.nef"');
    for (var i = 0; i < 8; i++) {
      log.add(r'[Export] failed: cannot open C:\Users\Bob\a b.nef');
    }
  });

  Future<void> export(WidgetTester tester, String format) async {
    await tester.pumpWidget(const MaterialApp(home: DebugLogScreen()));
    await tester.tap(find.byTooltip('Export Log'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(format));
    for (var i = 0; i < 40 && find.byType(SnackBar).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(SnackBar), findsOneWidget);
    // The page reads the log every few seconds until it is closed.
    addTearDown(() => tester.pumpWidget(const SizedBox()));
  }

  File exported() => out.listSync().single as File;

  // Android would be asked for its own log.
  const linux = TargetPlatformVariant({TargetPlatform.linux});

  testWidgets('text: what the log comes from, the lines without names, and how many repeats were left out', (
    tester,
  ) async {
    await export(tester, 'Export as Text');
    final lines = exported().readAsLinesSync();
    expect(p.extension(exported().path), '.txt');
    expect(lines[0], startsWith('[App] app: '));
    expect(lines[1], '[App] settings: stylus_mode=true');
    expect(lines[2], isEmpty);
    expect(lines.skip(3).map((line) => line.substring(26)), [
      '[Photo] opening "<file 1>.nef"',
      for (var i = 0; i < 5; i++) '[Export] failed: cannot open <file 1>.nef',
      '[Log] left out 3 repeats of: [Export] failed: cannot open <file 1>.nef',
    ]);
  }, variant: linux);

  testWidgets('JSON: the same entries with time, level and tag', (tester) async {
    await export(tester, 'Export as JSON');
    final json = jsonDecode(exported().readAsStringSync()) as Map<String, Object?>;
    expect(json['about'], [startsWith('[App] app: '), '[App] settings: stylus_mode=true']);
    final entries = (json['entries']! as List).cast<Map<String, Object?>>();
    expect(entries, hasLength(7));
    expect(entries.first, {
      'time': log.entries.first.timestamp,
      'level': 'info',
      'tag': 'Photo',
      'message': '[Photo] opening "<file 1>.nef"',
    });
    expect(entries[1]['level'], 'error');
  }, variant: linux);

  testWidgets('a failed export is in the log too', (tester) async {
    out.deleteSync();
    File(out.path).writeAsStringSync('not a folder');
    final lines = <String>[], original = debugPrint;
    debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
    await export(tester, 'Export as Text');
    debugPrint = original;
    expect(find.textContaining('Export failed'), findsOneWidget);
    expect(lines.last, startsWith('[DebugLog] cannot export the log: '));
  }, variant: linux);
}
