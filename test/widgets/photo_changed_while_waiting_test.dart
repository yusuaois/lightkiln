// 等完再写的（读镜头数据库、读 LUT、选文件、对话框）：等的时候照片换了，不写到换上来的那张上，自己选了文件的说一句；
// 没有换的照常写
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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/render/cache/lut_texture_cache.dart';
import 'package:e4pix/services/ai/ai_color_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/services/lens/lensfun_database.dart';
import 'package:e4pix/services/lens/lensfun_xml.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/ai/ai_suggestion_dialog.dart';
import 'package:e4pix/widgets/develop/sections/lens/lens_section.dart';
import 'package:e4pix/widgets/develop/sections/local/local_section.dart';
import 'package:e4pix/widgets/develop/sections/lut/lut_section.dart';
import 'package:e4pix/widgets/develop/sections/preset/preset_section.dart';

import '../helpers/develop_harness.dart';
import '../helpers/test_lut.dart';
import '../helpers/translations.dart';

const _grid = SourceInfo(800, 600);
const _changed = '照片换了，没有套用';

const _lens = '''
<lensdatabase version="1">
  <camera><maker>Test</maker><model>Camera</model><mount>Test</mount><cropfactor>1</cropfactor></camera>
  <lens><maker>Test</maker><model>Prime 50mm</model><mount>Test</mount><focal value="50"/><cropfactor>1</cropfactor>
    <calibration><distortion model="ptlens" focal="50" a="0" b="0.01" c="0"/></calibration>
  </lens>
</lensdatabase>''';

/// 画面还停在 [path] 上：文档换了，图没有跟着换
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

  /// 要读镜头库的、要应用数据目录的（LUT 库）等到它完成；选文件的窗口开着，到 [picked] 给出文件
  late Completer<void> gate;
  late Completer<String> picked;

  setUp(() async {
    loadTranslations('zh-CN');
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    PackageInfo.setMockInitialValues(
      appName: 'e4pix',
      packageName: 'e4pix',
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
    final dir = Directory.systemTemp.createTempSync('e4pix_waiting_');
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
    // 不 dispose：ThumbnailRenderer 的 onDispose 里读 state，Riverpod 在调试模式下不允许
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        imageNotifierProvider.overrideWith(() => _Image(a, image)),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    // 两张照片里是同一个局部调整（批量同步过的就是这样）：写错了照片，在那里也找得到它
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
    // Riverpod 在这个区里排的刷新：测试的假时钟区里等不到它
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

  /// 真的读文件，和假时钟区里接着往下走，轮流来
  Future<void> drain(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 3)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  /// 等 [done] 成立。真的读写文件要多久说不准，最多等十秒（真实时间）
  Future<void> wait(WidgetTester tester, bool Function() done) async {
    final sw = Stopwatch()..start();
    while (!done() && sw.elapsed < const Duration(seconds: 10)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 3)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  /// 两张照片的 [read]
  (T, T) both<T>(T Function(EditDocument doc) read) {
    final shots = c.read(shotsNotifierProvider.notifier);
    return (read(shots.shotByPath(a)!.document!), read(shots.shotByPath(b)!.document!));
  }

  for (final switches in [true, false]) {
    final when = switches ? '照片换了' : '没有换';

    /// 已经开始了。等着的时候（换照片），再放行。放行之后要真的读写文件的给 [done]：等到它成立，再走一段
    Future<void> then(WidgetTester tester, FutureOr<void> Function() go, {bool Function()? done}) async {
      await drain(tester);
      if (switches) switchPhoto();
      await tester.pump();
      await go();
      if (done != null) await wait(tester, done);
      await drain(tester);
    }

    /// 没有套用的那一句出来了
    bool told() => find.text(_changed).evaluate().isNotEmpty;

    testWidgets('镜头「自动」，$when', (tester) async {
      gate = Completer<void>();
      await show(tester, const LensSection());
      await tester.tap(find.text('自动'));
      await then(tester, gate.complete);
      expect(both((d) => d.geometry.lens.distortionEnabled), (!switches, false));
    });

    testWidgets('选 LUT，$when', (tester) async {
      await show(tester, const LutSection());
      await tester.tap(find.text('未选择').first);
      await tester.pumpAndSettle();
      gate = Completer<void>();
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

    testWidgets('导入 LUT，$when', (tester) async {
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
      expect(c.read(lutLibraryNotifierProvider).value!.map((e) => e.name), contains('mine'), reason: '照样进库');
    });

    testWidgets('导入 XMP，$when', (tester) async {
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

    testWidgets('局部调整改名，$when', (tester) async {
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
    testWidgets('导入 XMP，丢下了白平衡：说一声${imported ? '' : '，别的一项都没有'}', (tester) async {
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
      picked.complete(file.path);
      await wait(tester, () => told.evaluate().isNotEmpty);
      expect(told, findsOneWidget);
      expect(find.textContaining('已导入 1 项'), imported ? findsOneWidget : findsNothing);
      expect(both((d) => d.develop.exposure).$1, imported ? 0.5 : 0);
      expect(both((d) => d.develop.temperature), before);
    });
  }

  testWidgets('镜头「自动」：文档已经是后一张、画面还是前一张时点的，两张都不写', (tester) async {
    await show(tester, const LensSection());
    switchPhoto();
    await tester.pump();
    await tester.tap(find.text('自动'));
    await drain(tester);
    expect(both((d) => d.geometry.lens.distortionEnabled), (false, false));
  });

  testWidgets('LUT 的菜单开着时照片换了：菜单关掉', (tester) async {
    await show(tester, const LutSection());
    await tester.tap(find.text('未选择').first);
    await tester.pumpAndSettle();
    expect(find.text(lut.name), findsOneWidget);
    switchPhoto();
    await tester.pumpAndSettle();
    expect(find.text(lut.name), findsNothing);
  });

  for (final switches in [true, false]) {
    testWidgets('AI 的建议，${switches ? '照片换了' : '没有换'}', (tester) async {
      final h = await DevelopHarness.pump(tester, prefs: {'ai_key_anthropic': 'key'});
      await tester.tap(find.byIcon(Icons.auto_awesome).first);
      await h.settle();
      if (switches) h.c.read(activeShotPathProvider.notifier).set(h.b);
      Navigator.of(tester.element(find.byType(AISuggestionDialog))).pop(
        AIColorSuggestion(reasoning: '', mood: '暖', raw: const {'exposure': 0.5}),
      );
      await h.settle();
      expect(h.c.read(documentProvider).doc!.develop.exposure, switches ? 0 : 0.5);
      expect(find.text(_changed), switches ? findsOneWidget : findsNothing);
      await h.finish();
    });
  }
}
