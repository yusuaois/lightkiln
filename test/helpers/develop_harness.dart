// 真的开发页（DevelopScreen）摆进测试里：图像不解码、主预览不画，其余（文档、照片列表、快捷键、焦点、预览区的手势）都是真的
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/theme/app_theme.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/thumbnail_renderer.dart';
import 'package:e4pix/screens/develop_screen.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';

class _Image extends ImageNotifier {
  _Image(this.first);
  final DecodedImageState first;

  @override
  Future<DecodedImageState?> build() async => first;

  void show(DecodedImageState s) => state = AsyncData(s);
}

class _NoRender extends ViewportRenderNotifier {
  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

/// 不连相机（真的那个在容器释放时还要读自己的状态）
class _NoCamera extends CameraNotifier {
  @override
  CameraState build() => const CameraState();
}

/// 不听换图、换 shader（真的那个在容器释放时还要读自己的状态）
class _Thumbnails extends ThumbnailRenderer {
  @override
  ThumbnailRenderState build() => const ThumbnailRenderState();
}

class DevelopHarness {
  DevelopHarness._(this.tester, this.source, this.c, this.a, this.b);

  final WidgetTester tester;
  final SourceInfo source;
  final ProviderContainer c;

  /// 列表里的两张照片；开着的是 [a]
  final String a, b;

  /// 摆出开发页。[size] 是窗口的逻辑尺寸，[source] 是照片的尺寸，[viewport] 是主预览的替身，[overrides] 是另外要换掉的
  static Future<DevelopHarness> pump(
    WidgetTester tester, {
    Size size = const Size(1400, 900),
    // 系统字号的倍数。用真的字体时给真的那个数
    double textScale = 0.5,
    SourceInfo source = const SourceInfo(6000, 4000),
    Map<String, Object> prefs = const {},
    ViewportRenderNotifier Function() viewport = _NoRender.new,
    List<Override> overrides = const [],
  }) async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false, ...prefs});
    // 启动时查更新，先要问现在是哪个版本
    PackageInfo.setMockInitialValues(
      appName: 'e4pix',
      packageName: 'e4pix',
      version: '3.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
    // 打开镜头那一页就去读镜头库，要问放在哪里：主机上没有人答。一直不答，它就停在那里
    const paths = MethodChannel('plugins.flutter.io/path_provider');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (_) => Completer<Object?>().future);
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => source;
    tester.view.physicalSize = size * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    final dir = Directory.systemTemp.createTempSync('e4pix_develop_');
    final a = p.join(dir.path, 'a.jpg'), b = p.join(dir.path, 'b.jpg');
    late ui.Image image;
    await tester.runAsync(() async {
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List(8 * 6 * 4), 8, 6, ui.PixelFormat.rgba8888, done.complete);
      image = await done.future;
    });
    addTearDown(() {
      SourceProbe.debugOverride = null;
      image.dispose();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
    final c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : source),
        imageNotifierProvider.overrideWith(
          () => _Image(
            DecodedImageState(
              path: a,
              uiImage: image,
              width: source.width,
              height: source.height,
              bitsPerChannel: 8,
              decodeTime: Duration.zero,
              convertTime: Duration.zero,
            ),
          ),
        ),
        viewportRenderProvider.overrideWith(viewport),
        cameraNotifierProvider.overrideWith(_NoCamera.new),
        thumbnailRendererProvider.overrideWith(_Thumbnails.new),
        shaderRegistryProvider.overrideWith((ref) async => ShaderRegistry.of(const {})),
        ...overrides,
      ],
    );
    addTearDown(c.dispose);
    c.listen(documentProvider, (_, _) {});
    await tester.runAsync(() async {
      File(a).writeAsBytesSync([0, 1, 2, 3]);
      File(b).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(a)!);
    c.read(documentProvider.notifier).applyLoaded(EditDocument(source: source));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          // 测试字体的每个字都是方的，比真的宽得多：缩小，面板才摆得下
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: const DevelopScreen(),
        ),
      ),
    );
    final h = DevelopHarness._(tester, source, c, a, b);
    await h.settle();
    return h;
  }

  /// 调度器的宽限期按真的时钟算：真的等一下，再让假时钟的定时器走完
  Future<void> settle() async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    sleep(const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 60));
  }

  /// 真的读写文件、解码在真的时钟里走，画面在假时钟里动：轮流来，到 [done]
  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  /// 画过的测试最后调用：主预览不渲染，松手后留着的笔迹要到期限才去掉
  Future<void> finish() async {
    await tester.pump(const Duration(seconds: 30));
    await settle();
  }

  Finder get view => find.byType(PreviewZoomView);
  Rect get rect => tester.getRect(find.byType(PreviewArea));
  Matrix4 get transform =>
      tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value;
  double get zoom => transform.getMaxScaleOnAxis();
}
