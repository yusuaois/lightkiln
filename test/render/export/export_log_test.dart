// What the debug log tells about exports: which photo, with which edits, how far it came, and why it failed.

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/export_config.dart';
import 'package:lightkiln/core/models/export_job.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/services/notifications/export_notification_service.dart';
import 'package:lightkiln/state/providers.dart';

import '../../helpers/fake_permissions.dart';
import '../../helpers/log_lines.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/test_lut.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FakePermissions();
    ExportNotificationService.debugShow = (_, _) {};
    dir = Directory.systemTemp.createTempSync('lightkiln_export_log_');
  });
  tearDown(() {
    ExportNotificationService.debugShow = null;
    dir.deleteSync(recursive: true);
  });

  Future<List<String>> export(Map<String, EditDocument?> photos, {String? to, bool shaders = true}) async {
    final registry = await loadShaderRegistry();
    final container = ProviderContainer(
      overrides: [
        shaderRegistryProvider.overrideWith((ref) async => shaders ? registry : throw StateError('no shaders')),
      ],
    );
    addTearDown(container.dispose);
    await container.read(shaderRegistryProvider.future).then((_) {}, onError: (_) {});
    final config = ExportConfig(
      format: ExportFormat.jpeg,
      jpegQuality: 90,
      filenameTemplate: '{name}_out',
      outputDir: to ?? dir.path,
      writeExif: false,
    );
    final lines = await logLines(() async {
      container.read(exportQueueProvider.notifier).enqueue([
        for (final (i, MapEntry(key: name, value: document)) in photos.entries.indexed)
          ExportJob(
            id: '$i',
            inputPath:
                (File(p.join(dir.path, name))..writeAsBytesSync(img.encodeJpg(img.Image(width: 24, height: 16)))).path,
            displayName: name,
            document: document,
            config: config,
            seq: i,
          ),
      ]);
      while (container.read(exportQueueProvider).any((job) => !job.isFinished)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    return [
      for (final line in lines)
        if (line.startsWith('[Export]'))
          line
              .replaceAll(RegExp(r', \d+ MB used(, \d+ MB free)?'), '')
              .replaceAll(RegExp(r'\d+ ms'), '0 ms')
              .replaceAll(RegExp(r'\d+\.\d s'), '0 s'),
    ];
  }

  const source = SourceInfo(24, 16);

  test('each photo has its edits at the start, and the stages and the result at the end', () async {
    final lines = await export({'a.jpg': null, 'my b.jpg': const EditDocument(source: source, develop: DevelopParams(exposure: 1))});
    expect(lines, [
      '[Export] 2 photos queued',
      '[Export] "a.jpg" started: jpeg 90, no edits',
      matches(
        RegExp(
          r'^\[Export\] "a\.jpg" done in 0 s \(decode 0 ms, render 0 ms, encode 0 ms, write 0 ms\), 24x16, \d+ B$',
        ),
      ),
      '[Export] "my b.jpg" started: jpeg 90, exposure 1.00',
      startsWith('[Export] "my b.jpg" done in 0 s'),
      '[Export] batch ended: 2 done, 0 failed, 0 cancelled',
    ]);
  });

  test('a failure has the stage and the error of the system', () async {
    final lines = await export({'a.jpg': null}, to: p.join(dir.path, 'a.jpg'));
    expect(lines.sublist(2), [
      matches(RegExp(r'^\[Export\] "a\.jpg" failed in write, 24x16, \d+ B after 0 s \(.*\): .*Exception: .* \(OS Error: ')),
      '[Export] batch ended: 0 done, 1 failed, 0 cancelled',
    ]);
  });

  test('a missing LUT fails while rendering', () async {
    await TestLut.create();
    final lines = await export({'a.jpg': const EditDocument(source: source, develop: DevelopParams(lutNameA: 'gone'))});
    expect(lines[1], '[Export] "a.jpg" started: jpeg 90, lutNameA');
    expect(lines[2], '[Export] "a.jpg" failed in render after 0 s (decode 0 ms, render 0 ms): LutMissingException: gone');
  });

  test('without shaders the photo is not exported', () async {
    final lines = await export({'a.jpg': null}, shaders: false);
    expect(lines[2], '[Export] "a.jpg" failed after 0 s: the shaders are not loaded');
  });
}
