// What the debug log tells about exports: which photo, with which edits, how far it came, and why it failed.
// And on iOS: into the photo library, and again when the user comes back.

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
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

  /// [to] is where to, null the photo library. [meanwhile] starts together with the queue.
  Future<List<String>> export(
    Map<String, EditDocument?> photos, {
    String? Function()? to,
    bool shaders = true,
    Future<void> Function()? meanwhile,
  }) async {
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
      outputDir: to == null ? dir.path : to(),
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
      await meanwhile?.call();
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
    final lines = await export({'a.jpg': null}, to: () => p.join(dir.path, 'a.jpg'));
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

  test('the photo library gets the file, with the name for it', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('lightkiln/photo_saver');
    final added = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      added.add(p.basename(call.arguments as String));
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final lines = await export({'a.jpg': null}, to: () => null);
    expect(added, ['a_out.jpg']);
    expect(lines.last, '[Export] batch ended: 1 done, 0 failed, 0 cancelled');
  });

  test('iOS: what fails after the user has left the app starts again when they are back', () async {
    final binding = TestWidgetsFlutterBinding.instance;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    final to = p.join(dir.path, 'a.jpg');
    final lines = await export(
      {'a.jpg': null, 'b.jpg': null},
      to: () => to,
      meanwhile: () async {
        final stopped = Completer<void>(), log = debugPrint;
        debugPrint = (message, {wrapWidth}) {
          log(message, wrapWidth: wrapWidth);
          if (message!.contains('starting again') && !stopped.isCompleted) stopped.complete();
        };
        await stopped.future;
        await File(to).rename('$to.moved');
        await Directory(to).create();
        binding
          ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
          ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      },
    );
    expect(lines[2], matches(r'^\[Export\] stopped because the user left the app, starting again: \w+Exception: '));
    expect(lines.last, startsWith('[Export] batch ended: 1 done, 1 failed'));
  });

  test('without shaders the photo is not exported', () async {
    final lines = await export({'a.jpg': null}, shaders: false);
    expect(lines[2], '[Export] "a.jpg" failed after 0 s: the shaders are not loaded');
  });
}
