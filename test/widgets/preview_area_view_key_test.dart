// PreviewArea 里 viewKey 的接线（阶段 6 审查的收尾：上一轮第 2 项的 bug 出在接线上——视图状态跟着哪个键走）
//
// `preview_zoom_view_test.dart` 测的是 `PreviewZoomView` 自己：给它什么 viewKey、它怎么办。这里测的是
// **PreviewArea 给它的是什么**：`imageNotifierProvider` 的状态 → `_PreviewContent`（以 `ObjectKey(uiImage)` 为键，
// 换一个 uiImage 对象整个重建）→ `_buildCroppedPreview` 里 `viewKey = ('view', 照片路径, 输出宽, 输出高)` →
// `PreviewZoomView`。经过真的 PreviewArea、真的文档状态、真的手势（鼠标滚轮放大）：
//   - 放大到 3× → 同一张照片换一个新的 uiImage 对象（PPG → AHD、像素挂上）：缩放和平移保持，两个 provider 与
//     控制器一致；
//   - 换成另一张照片：复位成适应窗口，provider 是新值；
//   - 提交裁剪（输出尺寸变了，控件没有重建）：复位。
//
// 替身只有不属于这条接线的东西：图像状态（不解码，直接给 `DecodedImageState`）、主预览的渲染
// （`ViewportRenderNotifier` 换成不画的：这里看的是视图的变换，不是像素）、shader 注册表（空的：没有东西要画）。
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/preview_area.dart';

const _grid = SourceInfo(800, 600);

/// 预览区的大小（视口）；画面 800 × 600 按 contain 摆进去是 400 × 300
const _viewport = Size(400, 400);

class _Image extends ImageNotifier {
  _Image(this.first);
  final DecodedImageState first;

  @override
  Future<DecodedImageState?> build() async => first;

  void show(DecodedImageState s) => state = AsyncData(s);
}

/// 不画的主预览：挂上 / 卸下照常被调用，状态一直是空的
class _NoRender extends ViewportRenderNotifier {
  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

void main() {
  late ProviderContainer c;
  late Directory dir;
  late _Image images;
  final made = <ui.Image>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_preview_area_');
    addTearDown(() {
      SourceProbe.debugOverride = null;
      for (final i in made) {
        i.dispose();
      }
      made.clear();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<ui.Image> newImage(WidgetTester tester) async {
    late ui.Image image;
    await tester.runAsync(() async {
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List(8 * 6 * 4), 8, 6, ui.PixelFormat.rgba8888, done.complete);
      image = await done.future;
    });
    made.add(image);
    return image;
  }

  DecodedImageState decoded(String path, ui.Image image, {bool preliminary = false}) => DecodedImageState(
    path: path,
    uiImage: image,
    width: _grid.width,
    height: _grid.height,
    bitsPerChannel: 8,
    decodeTime: Duration.zero,
    convertTime: Duration.zero,
    isPreliminary: preliminary,
  );

  /// 导入两张图、选中第一张，把 PreviewArea 摆出来，显示第一张
  Future<(String, String)> start(WidgetTester tester) async {
    final a = p.join(dir.path, 'a.jpg'), b = p.join(dir.path, 'b.jpg');
    final first = await newImage(tester);
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        imageNotifierProvider.overrideWith(() => images = _Image(decoded(a, first, preliminary: true))),
        viewportRenderProvider.overrideWith(_NoRender.new),
        shaderRegistryProvider.overrideWith((ref) async => ShaderRegistry.of(const {})),
      ],
    );
    addTearDown(c.dispose);
    c.listen(documentProvider, (_, _) {});
    await tester.runAsync(() async {
      File(a).writeAsBytesSync([0, 1, 2, 3]);
      File(b).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    });
    final shots = c.read(shotsNotifierProvider.notifier);
    c.read(selectShotProvider)(shots.shotByPath(a)!);
    c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: _grid));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox.fromSize(size: _viewport, child: const PreviewArea()),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    expect(find.byType(PreviewZoomView), findsOneWidget, reason: 'PreviewArea 把主预览摆出来了');
    return (a, b);
  }

  Matrix4 controller(WidgetTester tester) =>
      tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value;
  Object viewKey(WidgetTester tester) => tester.widget<PreviewZoomView>(find.byType(PreviewZoomView)).viewKey;
  Object zoomViewState(WidgetTester tester) => tester.state(find.byType(PreviewZoomView));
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

  testWidgets('放大 3× → 同一张照片换 uiImage（PPG → AHD、像素挂上）：缩放和平移保持；换照片：复位', (tester) async {
    final (a, b) = await start(tester);
    expect(controller(tester), Matrix4.identity());

    await zoomAt(tester, const Offset(300, 120), 3);
    final zoomed = controller(tester).clone();
    expect(zoomed.getMaxScaleOnAxis(), closeTo(3, 1e-6));
    expect(zoomed.getTranslation().x, lessThan(-100), reason: '放大的中心不在左上角：有平移');
    expectConsistent(tester, '放大之后');

    // 同一张照片、新的 uiImage 对象：_PreviewContent 的键变了，PreviewZoomView 整个重建
    final before = zoomViewState(tester);
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(identical(zoomViewState(tester), before), isFalse, reason: '控件确实重建了（新的控制器）');
    expect(controller(tester), zoomed, reason: '同一张照片换图：缩放和平移原样保留');
    expectConsistent(tester, '同一张照片换图之后');
    expect(viewKey(tester), ('view', a, 800.0, 600.0), reason: '还是同一个画面');

    // 再换一次（像素挂上之后又换成 AHD）：仍然保持
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), zoomed);
    expectConsistent(tester, '第二次换图之后');

    // 另一张照片
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(b)!);
    c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: _grid));
    images.show(decoded(b, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), Matrix4.identity(), reason: '换照片：适应窗口');
    expect(zoom(), 1.0);
    expect(published(), Matrix4.identity());
    expectConsistent(tester, '换照片之后');
    expect(viewKey(tester), ('view', b, 800.0, 600.0));

    // 换回第一张：也是「换了照片」，不把以前的 3× 找回来
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(a)!);
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), Matrix4.identity());
    expectConsistent(tester, '换回第一张之后');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('放大 3× → 提交裁剪（输出尺寸变了，控件没有重建）：复位并发布；之后同一张照片换图不把 3× 带回来', (tester) async {
    final (a, _) = await start(tester);
    await zoomAt(tester, const Offset(300, 120), 3);
    expect(zoom(), closeTo(3, 1e-6));
    final before = zoomViewState(tester);

    // 提交裁剪 = 文档的裁剪框变了（commitCrop 写进文档的就是这个）：输出从 800 × 600 变成 400 × 600
    c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(geometry: d.geometry.copyWith(crop: const CropBox(x: 0.25, y: 0, width: 0.5, height: 1))),
    );
    await settle(tester);
    expect(identical(zoomViewState(tester), before), isTrue, reason: '同一个 uiImage：控件没有重建，只是 viewKey 变了');
    expect(controller(tester), Matrix4.identity(), reason: '输出尺寸变了：适应窗口');
    expect(zoom(), 1.0);
    expectConsistent(tester, '提交裁剪之后');
    expect(viewKey(tester), ('view', a, 400.0, 600.0));

    // 裁剪之后的画面上放大，再换图（AHD）：保持的是裁剪之后的这个变换
    await zoomAt(tester, const Offset(200, 200), 2);
    final zoomed = controller(tester).clone();
    expect(zoomed.getMaxScaleOnAxis(), closeTo(2, 1e-6));
    images.show(decoded(a, await newImage(tester)));
    await settle(tester);
    expect(controller(tester), zoomed);
    expectConsistent(tester, '裁剪之后换图');

    // 撤销裁剪：输出尺寸变回去，也是另一个画面
    c.read(documentProvider.notifier).undo();
    await settle(tester);
    expect(controller(tester), Matrix4.identity(), reason: '撤销裁剪：输出尺寸变回去，也是另一个画面');
    expectConsistent(tester, '撤销裁剪之后');
    expect(viewKey(tester), ('view', a, 800.0, 600.0));
    await tester.pump(const Duration(seconds: 1));
  });
}

/// 走完重建之后的几拍：provider 的更新、PreviewZoomView 延后一拍的发布、PreviewArea 推到微任务里的尺寸
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}
