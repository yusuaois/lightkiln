// Actions that write after waiting (reading the lens database or a LUT, choosing a file, a dialog).
// When the photo changes meanwhile, nothing is written to the new one, and if the user chose a
// file, a message says so. Without a change they write as usual.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/render/cache/lut_texture_cache.dart';
import 'package:lightkiln/services/ai/ai_color_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/services/lens/lensfun_database.dart';
import 'package:lightkiln/services/lens/lensfun_xml.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/ai/ai_suggestion_dialog.dart';
import 'package:lightkiln/widgets/develop/sections/lens/lens_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/sections/lut/lut_section.dart';
import 'package:lightkiln/widgets/develop/sections/preset/preset_section.dart';

import '../helpers/develop_harness.dart';
import '../helpers/log_lines.dart';
import '../helpers/test_lut.dart';
import '../helpers/translations.dart';

const _grid = SourceInfo(800, 600);
const _changed = '照片已切换，未应用';

const _lens = '''
<lensdatabase version="1">
  <camera><maker>Test</maker><model>Camera</model><mount>Test</mount><cropfactor>1</cropfactor></camera>
  <lens><maker>Test</maker><model>Prime 50mm</model><mount>Test</mount><focal value="50"/><cropfactor>1</cropfactor>
    <calibration><distortion model="ptlens" focal="50" a="0" b="0.01" c="0"/></calibration>
  </lens>
</lensdatabase>''';

/// The picture still shows [path]: the document has changed and the image has not.
class _Image extends ImageNotifier {
  _Image(this.path, this.image);
  final String path;
  final ui.Image image;

  @override
  Future<DecodedImageState?> build() async => DecodedImageState(
    path: path,
    uiImage: image,
    width: _grid.width,
    height: _grid.height,
    bitsPerChannel: 8,
    metadata: const RawMetadata(
      iso: 100,
      shutter: 0.01,
      aperture: 4,
      focalLength: 50,
      cameraMake: 'Test',
      cameraModel: 'Camera',
      lensModel: 'Prime 50mm',
      timestamp: null,
      cameraWhiteBalance: [1, 1, 1, 1],
    ),
    decodeTime: Duration.zero,
    convertTime: Duration.zero,
  );
}

void main() {
  late ProviderContainer c;
  late TestLut lut;
  late String support, a, b;

  /// What needs the lens database or the app data folder (LUT library) waits until it completes.
  /// The file picker stays open until [picked] gives a file.
  late Completer<void> gate;
  late Completer<String> picked;

  setUp(() async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    PackageInfo.setMockInitialValues(
      appName: 'Lightkiln',
      packageName: 'lightkiln',
      version: '0',
      buildNumber: '0',
      buildSignature: '',
    );
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    lut = await TestLut.create();
    support = (await getApplicationSupportDirectory()).path;
    File(p.join(support, 'lensfun', 'test.xml'))
      ..createSync(recursive: true)
      ..writeAsStringSync(_lens);
    final lenses = await readLensfunDir(p.join(support, 'lensfun'));
    LensfunDatabase.debugOverride = LensfunDatabase.forTest(support, read: (_) => gate.future.then((_) => lenses));
    addTearDown(() => LensfunDatabase.debugOverride = null);
    gate = Completer<void>()..complete();
    picked = Completer<String>();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async {
      await gate.future;
      return support;
    });
    const picker = MethodChannel('miguelruivo.flutter.plugins.filepicker');
    messenger.setMockMethodCallHandler(picker, (_) async {
      final path = await picked.future;
      return [
        {'path': path, 'name': p.basename(path), 'size': File(path).lengthSync()},
      ];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
    final dir = Directory.systemTemp.createTempSync('lightkiln_waiting_');
    addTearDown(() => dir.deleteSync(recursive: true));
    a = p.join(dir.path, 'a.jpg');
    b = p.join(dir.path, 'b.jpg');
    for (final path in [a, b]) {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
    }
    final pixels = Completer<ui.Image>();
    ui.decodeImageFromPixels(Uint8List(4 * 3 * 4), 4, 3, ui.PixelFormat.rgba8888, pixels.complete);
    final image = await pixels.future;
    addTearDown(image.dispose);
    // Not disposed: the onDispose of ThumbnailRenderer reads state, which Riverpod does not allow
    // in debug mode.
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        imageNotifierProvider.overrideWith(() => _Image(a, image)),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    // Both photos have the same local adjustment, as after a batch sync, so a write to the wrong
    // photo would find it there too.
    for (final path in [b, a]) {
      c.read(activeShotPathProvider.notifier).set(path);
      c.read(documentProvider.notifier).apply(
        (d) => d.copyWith(
          locals: [
            LocalAdjustment(
              id: const NodeId('l_a'),
              components: const [BrushComponent(id: NodeId('c_a'))],
              effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
            ),
          ],
        ),
      );
    }
    await c.read(lutLibraryNotifierProvider.future);
    await c.read(imageNotifierProvider.future);
    // Refreshes that Riverpod queued in this zone. The fake clock zone of the test cannot wait for
    // them.
    await pumpEventQueue();
  });

  void switchPhoto() => c.read(activeShotPathProvider.notifier).set(b);

  Future<void> show(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(body: SizedBox(width: 400, child: child)),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// Real file reads take turns with the work that continues in the fake clock zone.
  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 3)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  /// Waits until [done] holds. Real file access takes an unknown time, so wait up to ten seconds of
  /// real time.
  Future<void> wait(WidgetTester tester, bool Function() done) async {
    final sw = Stopwatch()..start();
    while (!done() && sw.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 3)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  /// [read] of both photos.
  (T, T) both<T>(T Function(EditDocument doc) read) {
    final shots = c.read(shotsNotifierProvider.notifier);
    return (read(shots.shotByPath(a)!.document!), read(shots.shotByPath(b)!.document!));
  }

  for (final switches in [true, false]) {
    final when = switches ? 'photo changed' : 'not changed';

    /// It has started. Changes the photo while it waits and then lets it go on. Pass [done] when
    /// real file access follows: waits until it holds and then runs a bit longer.
    Future<void> then(WidgetTester tester, FutureOr<void> Function() go, {bool Function()? done}) async {
      await drain(tester);
      if (switches) switchPhoto();
      await tester.pump();
      await go();
      if (done != null) await wait(tester, done);
      await drain(tester);
    }

    /// The message that nothing was applied is shown.
    bool told() => find.text(_changed).evaluate().isNotEmpty;

    testWidgets('auto lens correction, $when', (tester) async {
      gate = Completer<void>();
      await show(tester, const LensSection());
      await tester.tap(find.text('自动'));
      await then(tester, gate.complete);
      expect(both((d) => d.geometry.lens.distortionEnabled), (!switches, false));
    });

    testWidgets('choose a LUT, $when', (tester) async {
      await show(tester, const LutSection());
      await tester.tap(find.text('未选择').first);
      await tester.pumpAndSettle();
      gate = Completer<void>();
      // A read that the open menu has started for its thumbnail would not wait at the gate, and the
      // choice would share it.
      LutTextureCache.instance.clear();
      await tester.tap(find.text(lut.name));
      await then(
        tester,
        gate.complete,
        done: () => switches
            ? LutTextureCache.instance.peek(lut.name) != null
            : both((d) => d.develop.lutNameA).$1 == lut.name,
      );
      expect(both((d) => d.develop.lutNameA), (switches ? '' : lut.name, ''));
      expect(find.text(_changed), findsNothing);
    });

    testWidgets('import a LUT, $when', (tester) async {
      final file = File(p.join(p.dirname(a), 'mine.cube'))
        ..writeAsStringSync(['LUT_3D_SIZE 2', for (var i = 0; i < 8; i++) '0 0 0'].join('\n'));
      await show(tester, const LutSection());
      await tester.tap(find.byTooltip('导入 .cube').first);
      await then(
        tester,
        () => picked.complete(file.path),
        done: () => switches ? told() : both((d) => d.develop.lutNameA).$1 == 'mine',
      );
      expect(both((d) => d.develop.lutNameA), (switches ? '' : 'mine', ''));
      expect(find.text(_changed), switches ? findsOneWidget : findsNothing);
      expect(c.read(lutLibraryNotifierProvider).value!.map((e) => e.name), contains('mine'), reason: 'goes into the library all the same');
    });

    testWidgets('import an XMP, $when', (tester) async {
      final file = File(p.join(p.dirname(a), 'mine.xmp'))
        ..writeAsStringSync(
          '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
          '<rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Exposure2012="+0.50"/>'
          '</rdf:RDF></x:xmpmeta>',
        );
      await show(
        tester,
        Consumer(
          builder: (context, ref, _) =>
              TextButton(onPressed: () => importXmpPreset(context, ref), child: const Text('go')),
        ),
      );
      await tester.tap(find.text('go'));
      await then(
        tester,
        () => picked.complete(file.path),
        done: () => switches ? told() : both((d) => d.develop.exposure).$1 == 0.5,
      );
      expect(both((d) => d.develop.exposure), (switches ? 0 : 0.5, 0));
      expect(find.text(_changed), switches ? findsOneWidget : findsNothing);
    });

    testWidgets('rename a local adjustment, $when', (tester) async {
      await show(tester, const LocalPanel());
      await tester.tap(find.byIcon(Icons.edit_outlined));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '天空');
      await then(tester, () => tester.testTextInput.receiveAction(TextInputAction.done));
      expect(both((d) => d.locals.single.name), (switches ? '' : '天空', ''));
      expect(find.text(_changed), findsNothing);
    });
  }

  for (final (fields, imported) in [('crs:Exposure2012="+0.50" ', true), ('', false)]) {
    testWidgets('import an XMP and drop its white balance: says so${imported ? '' : ', without any other setting'}', (tester) async {
      final file = File(p.join(p.dirname(a), 'lr.xmp'))
        ..writeAsStringSync(
          '<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
          '<rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" $fields'
          'crs:WhiteBalance="Custom" crs:Temperature="4500"/></rdf:RDF></x:xmpmeta>',
        );
      await show(
        tester,
        Consumer(
          builder: (context, ref, _) =>
              TextButton(onPressed: () => importXmpPreset(context, ref), child: const Text('go')),
        ),
      );
      final before = both((d) => d.develop.temperature);
      await tester.tap(find.text('go'));
      final told = find.textContaining('未导入白平衡');
      await drain(tester);
      final lines = await logLines(() async {
        picked.complete(file.path);
        await wait(tester, () => told.evaluate().isNotEmpty);
      });
      expect(told, findsOneWidget);
      expect(lines, contains('[Presets] "lr.xmp" has ${imported ? 1 : 0} settings, without its white balance'));
      expect(find.textContaining('已导入 1 项'), imported ? findsOneWidget : findsNothing);
      expect(both((d) => d.develop.exposure).$1, imported ? 0.5 : 0);
      expect(both((d) => d.develop.temperature), before);
    });
  }

  testWidgets('import a damaged XMP: the message says once that it failed and why, and so does the log', (tester) async {
    final file = File(p.join(p.dirname(a), 'cut.xmp'))..writeAsStringSync('<html');
    await show(
      tester,
      Consumer(
        builder: (context, ref, _) => TextButton(onPressed: () => importXmpPreset(context, ref), child: const Text('go')),
      ),
    );
    await tester.tap(find.text('go'));
    await drain(tester);
    final lines = await logLines(() async {
      picked.complete(file.path);
      await wait(tester, () => find.byType(SnackBar).evaluate().isNotEmpty);
    });
    expect(lines, contains(startsWith('[Presets] cannot import "cut.xmp", 5 B, starts with 3C 68 74 6D 6C: FormatException: ')));
    final message = tester.widget<Text>(find.descendant(of: find.byType(SnackBar), matching: find.byType(Text))).data!;
    expect(message, startsWith('XMP 导入失败：'));
    expect(message.substring('XMP 导入失败：'.length), allOf(isNotEmpty, isNot(contains('导入失败')), isNot(contains('Exception'))));
  });

  testWidgets('auto lens correction tapped while the document is already the next photo and the picture still the previous one: writes to neither', (tester) async {
    await show(tester, const LensSection());
    switchPhoto();
    await tester.pump();
    await tester.tap(find.text('自动'));
    await drain(tester);
    expect(both((d) => d.geometry.lens.distortionEnabled), (false, false));
  });

  testWidgets('photo changed while the LUT menu is open: the menu closes', (tester) async {
    await show(tester, const LutSection());
    await tester.tap(find.text('未选择').first);
    await tester.pumpAndSettle();
    expect(find.text(lut.name), findsOneWidget);
    switchPhoto();
    await tester.pumpAndSettle();
    expect(find.text(lut.name), findsNothing);
  });

  for (final switches in [true, false]) {
    testWidgets('AI suggestion, ${switches ? 'photo changed' : 'not changed'}', (tester) async {
      final h = await DevelopHarness.pump(tester, prefs: {'ai_key_anthropic': 'key'});
      await tester.tap(find.byIcon(Icons.auto_awesome).first);
      await h.settle();
      if (switches) h.c.read(activeShotPathProvider.notifier).set(h.b);
      Navigator.of(tester.element(find.byType(AISuggestionDialog))).pop(
        AIColorSuggestion(reasoning: '', mood: 'warm', raw: const {'exposure': 0.5}),
      );
      await h.settle();
      expect(h.c.read(documentProvider).doc!.develop.exposure, switches ? 0 : 0.5);
      expect(find.text(_changed), switches ? findsOneWidget : findsNothing);
      await h.finish();
    });
  }
}
