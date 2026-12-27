// 预览区的缩放 / 平移与 provider 的一致（阶段 6 审查的收尾，第 2 项）
//
// 缩放和平移在 InteractiveViewer 的控制器里，`zoomScaleProvider` / `viewportTransformProvider` 是它发布出去的
// 值：tile 按它们选层、选可见的 tile，画笔的光标和提交的半径除以它们。控件（PreviewZoomView）在换图时重建
// （`_PreviewContent` 以 `ObjectKey(uiImage)` 为键），新的控制器是适应窗口，而 provider 里还是上一个控件留下的
// 3×：tile 只画旧视口那一小块，画的笔画半径是所选大小的三分之一。
//
// 规则（你的决定）：同一个画面（同一张照片、同样的输出尺寸）之内的重建——PPG → AHD 换图、开关取色器 / 全屏、
// 进出对比 / 水印预览——保留缩放和平移；换照片、输出尺寸变了（提交裁剪）复位成适应窗口，并把新值发布出去。
//
// 真实控件、真实手势：用鼠标滚轮放大（InteractiveViewer 自己处理），在里面的 LocalMaskOverlay 上画一笔。

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/preview_zoom.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';

import '../helpers/temp_dir.dart';

const _grid = SourceInfo(800, 600);

/// 视口比画面高：画面上下各留 50（与真实的预览区一样，画面居中）
const _viewport = Size(400, 400);
const _display = Size(400, 300);

const _localId = NodeId('l_brush');
const _viewA = ('view', 'a.jpg', 800.0, 600.0);

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// 测试的最后（还在假时钟区里）删掉临时目录（[deleteTempDirIn]）
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_zoom_view_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    // 这里的判据按画笔大小 0.03 写的（当时的默认值）：显式设上，不跟着默认值变
    c.read(brushSettingsProvider.notifier).setRadius(0.03);
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(developToolProvider.notifier).set(DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_localId);
  }

  /// [imageKey] 变了 = 控件整个重建（真实的预览区里是 `ObjectKey(uiImage)`、或者换到另一个位置）
  Widget host({
    required Object imageKey,
    required Object viewKey,
    Size viewport = _viewport,
    Size display = _display,
  }) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: viewport,
            child: KeyedSubtree(
              key: ValueKey(imageKey),
              child: PreviewZoomView(
                onTapNoZoom: () {},
                viewKey: viewKey,
                displaySize: display,
                child: Center(
                  child: SizedBox.fromSize(
                    size: display,
                    child: LocalMaskOverlay(imageDisplaySize: display),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Matrix4 controller(WidgetTester tester) =>
      tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value;
  double zoom() => c.read(zoomScaleProvider);
  Matrix4 published() => c.read(viewportTransformProvider);

  /// 屏幕上与 provider 里是同一个变换
  void expectConsistent(WidgetTester tester, String where) {
    final m = controller(tester);
    expect(published(), m, reason: '$where：viewportTransformProvider 与控制器不一致');
    expect(zoom(), closeTo(m.getMaxScaleOnAxis(), 1e-9), reason: '$where：zoomScaleProvider 与控制器不一致');
  }

  /// 鼠标滚轮在 [at]（视口坐标）处放大 [factor] 倍
  Future<void> zoomAt(WidgetTester tester, Offset at, double factor) async {
    final pointer = TestPointer(7, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(at));
    await tester.sendEventToBinding(pointer.scroll(Offset(0, -200 * math.log(factor))));
    await tester.pump();
  }

  /// 画一笔，返回提交的半径（C 像素）
  Future<double> strokeRadius(WidgetTester tester) async {
    BrushComponent brush() =>
        c.read(documentProvider).doc!.localById(_localId)!.components.single as BrushComponent;
    final before = brush().strokes.length;
    final g = await tester.startGesture(const Offset(100, 200), kind: PointerDeviceKind.touch);
    for (var i = 0; i < 10; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await g.up();
    await tester.pump();
    expect(brush().strokes, hasLength(before + 1));
    return brush().strokes.last.radius;
  }

  /// 视口正中看到的是画面上的哪一点（0..1，相对显示的画面）
  Offset centerOnImage(Matrix4 m, Size viewport, Size display) {
    final s = m.getMaxScaleOnAxis(), t = m.getTranslation();
    double axis(double t0, double v, double d) => ((v / 2 - t0) / s - (v - d) / 2) / d;
    return Offset(axis(t.x, viewport.width, display.width), axis(t.y, viewport.height, display.height));
  }

  // 默认的画笔大小：输出宽度的 3%
  const selected = 0.03 * 800;

  testWithDir('放大到 3× 后换一张照片：屏幕是适应窗口，两个 provider 跟着复位；画的一笔是所选的大小', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(120, 180), 3);
    expect(zoom(), closeTo(3, 1e-6));
    expectConsistent(tester, '放大之后');
    expect(await strokeRadius(tester), closeTo(selected / 3, 1e-6), reason: '3× 下画的笔画在屏幕上一样大');

    // 另一张照片：新的 uiImage 对象，控件重建
    await tester.pumpWidget(host(imageKey: 'B', viewKey: ('view', 'b.jpg', 800.0, 600.0)));
    await tester.pump();
    expect(controller(tester), Matrix4.identity(), reason: '换照片：适应窗口');
    expectConsistent(tester, '换照片之后');
    expect(zoom(), 1.0);
    expect(await strokeRadius(tester), closeTo(selected, 1e-6), reason: '提交的半径等于所选大小');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('同一张照片换了 uiImage（PPG → AHD）、控件换了位置（取色器、全屏）：缩放和平移保留', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A-ppg', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(300, 120), 3);
    final before = controller(tester).clone();
    expect(before.getMaxScaleOnAxis(), closeTo(3, 1e-6));
    expect(before.getTranslation().x, lessThan(-100), reason: '放大的中心不在左上角：有平移');

    await tester.pumpWidget(host(imageKey: 'A-ahd', viewKey: _viewA));
    await tester.pump();
    expect(controller(tester), before, reason: '同一个画面：缩放和平移原样保留');
    expectConsistent(tester, '同一张照片重建之后');
    expect(await strokeRadius(tester), closeTo(selected / 3, 1e-6));
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('按着中键平移的时候控件重建了：抬起不出错，再按下照常平移', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A-ppg', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(200, 200), 3);

    /// 按住中键往左拖，还没抬起；画面跟着走了
    Future<TestGesture> pan() async {
      final before = controller(tester).getTranslation().x;
      final g = await tester.startGesture(
        const Offset(200, 200),
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      for (var i = 0; i < 5; i++) {
        await g.moveBy(const Offset(-12, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(controller(tester).getTranslation().x, lessThan(before - 40));
      return g;
    }

    final held = await pan();
    await tester.pumpWidget(host(imageKey: 'A-ahd', viewKey: _viewA));
    await tester.pump();
    await held.up();
    await tester.pump();
    expect(tester.takeException(), isNull);
    await (await pan()).up();
    await tester.pump(const Duration(seconds: 1));
    expectConsistent(tester, '重建之后又平移');
  });

  testWithDir('控件没有重建、输出尺寸变了（提交裁剪）：复位并发布', (tester) async {
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'A', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(300, 120), 3);
    expect(zoom(), closeTo(3, 1e-6));

    const cropped = Size(300, 300);
    await tester.pumpWidget(
      host(imageKey: 'A', viewKey: ('view', 'a.jpg', 600.0, 600.0), display: cropped),
    );
    await tester.pump();
    expect(controller(tester), Matrix4.identity());
    expectConsistent(tester, '输出尺寸变了之后');
    expect(zoom(), 1.0);

    // 回到原来的输出尺寸（撤销裁剪）也是另一个画面：不把以前的 3× 找回来
    await tester.pumpWidget(host(imageKey: 'A', viewKey: _viewA));
    await tester.pump();
    expect(controller(tester), Matrix4.identity());
    expectConsistent(tester, '撤销裁剪之后');
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('视口大小变了（进出全屏）：画面在屏幕上的大小不变，视口正中仍是画面上的同一点，不出界', (tester) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await open(tester);
    await tester.pumpWidget(host(imageKey: 'small', viewKey: _viewA));
    await tester.pump();
    await zoomAt(tester, const Offset(290, 240), 3);
    final small = controller(tester).clone();
    final at = centerOnImage(small, _viewport, _display);

    // 全屏：视口 800×700，画面 800×600
    const bigViewport = Size(800, 700), bigDisplay = Size(800, 600);
    await tester.pumpWidget(
      host(imageKey: 'fullscreen', viewKey: _viewA, viewport: bigViewport, display: bigDisplay),
    );
    await tester.pump();
    final big = controller(tester);
    expect(big.getMaxScaleOnAxis(), closeTo(1.5, 1e-6), reason: '适应窗口的画面大了一倍，倍数是原来的一半');
    final atBig = centerOnImage(big, bigViewport, bigDisplay);
    expect(atBig.dx, closeTo(at.dx, 1e-6));
    expect(atBig.dy, closeTo(at.dy, 1e-6));
    expectConsistent(tester, '进全屏之后');

    // 退出全屏
    await tester.pumpWidget(host(imageKey: 'small again', viewKey: _viewA));
    await tester.pump();
    final back = controller(tester);
    expect(back.getMaxScaleOnAxis(), closeTo(3, 1e-6));
    expect(back.getTranslation().x, closeTo(small.getTranslation().x, 1e-6));
    expect(back.getTranslation().y, closeTo(small.getTranslation().y, 1e-6));
    expectConsistent(tester, '退出全屏之后');
    await tester.pump(const Duration(seconds: 1));
  });

  test('换到另一个视口：平移收在边界之内（放大后的内容盖住视口）', () {
    PreviewFrame frame(Size viewport, Size display) => PreviewFrame(viewport: viewport, display: display, dpr: 3);
    final from = frame(_viewport, _display);
    // 小视口里平移到最右下角
    const s = 4.0;
    final m = Matrix4.identity()
      ..translateByDouble(-(s - 1) * 400, -(s - 1) * 400, 0, 1)
      ..scaleByDouble(s, s, 1, 1);
    for (final (viewport, display) in [
      (const Size(900, 500), const Size(666, 500)),
      (const Size(300, 700), const Size(300, 225)),
      (const Size(400, 400), const Size(400, 300)),
    ]) {
      final r = frame(viewport, display).refit(m, from);
      final z = r.getMaxScaleOnAxis();
      expect(z * display.width, closeTo(s * _display.width, 1e-9), reason: '画面在屏幕上的大小不变');
      final t = r.getTranslation();
      expect(t.x, inInclusiveRange(-(z - 1) * viewport.width - 1e-9, 0), reason: '$viewport');
      expect(t.y, inInclusiveRange(-(z - 1) * viewport.height - 1e-9, 0), reason: '$viewport');
    }
    // 没有放大：就是适应窗口
    expect(
      frame(const Size(900, 500), const Size(666, 500)).refit(Matrix4.identity(), from),
      Matrix4.identity(),
    );
  });
}
