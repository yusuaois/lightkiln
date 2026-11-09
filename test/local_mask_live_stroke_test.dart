// 局部画笔涂抹中的红色示意（5c 手测 B6：涂抹中只按内圈显示，松手后的实际蒙版按外圈显示）：
// 涂抹中的这一笔由统一光栅化器画（LiveStrokeRaster），半径、硬度、不透明度与松手后提交的笔画相同，
// 所以柔边衰减与最终蒙版一致；它和已有的蒙版在同一层里合成后一起着色（涂 = 加，擦 / 反相 = 减）。
//
// 真实控件、真实手势、真实 DocumentNotifier（与 overlay_fast_touch_test 同一套搭法）。
// 显示坐标 × 2 = C 坐标（没有几何）。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/render_helpers.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _down = Offset(100, 150);
const _localId = NodeId('l_brush');

Widget _host(ProviderContainer c) => UncontrolledProviderScope(
  container: c,
  child: const MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(width: 400, height: 300, child: LocalMaskOverlay(imageDisplaySize: _size)),
      ),
    ),
  ),
);

void main() {
  late ShaderRegistry shaders;
  late ProviderContainer c;
  late Directory dir;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_live_stroke_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
        shaderRegistryProvider.overrideWith((ref) async => shaders),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester, {bool invert = false}) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      await c.read(shaderRegistryProvider.future);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: _localId,
            invert: invert,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(_localId);
  }

  LocalMaskOverlayPainter painter(WidgetTester tester) =>
      tester
              .widget<CustomPaint>(
                find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)),
              )
              .painter!
          as LocalMaskOverlayPainter;

  Future<int> alphaAt(WidgetTester tester, ui.Image img, ui.Rect rect, ui.Offset at) async {
    final bd = await tester.runAsync(() => img.toByteData(format: ui.ImageByteFormat.rawRgba));
    final px = bd!.buffer.asUint8List();
    final sx = img.width / rect.width, sy = img.height / rect.height;
    final ix = ((at.dx - rect.left) * sx).floor(), iy = ((at.dy - rect.top) * sy).floor();
    return px[(iy * img.width + ix) * 4 + 3];
  }

  testWidgets('涂抹中的示意与提交的笔画同一个半径、硬度、不透明度，由统一光栅化器画', (tester) async {
    await open(tester);
    c.read(brushSettingsProvider.notifier)
      ..setHardness(0.4)
      ..setFlow(0.6);
    await tester.pumpWidget(_host(c));

    final g = await tester.startGesture(_down, kind: PointerDeviceKind.touch);
    for (var i = 0; i < 8; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    // 让光栅化跑完（GPU 工作在真实异步里）
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
    await tester.pump();
    final live = painter(tester);
    expect(live.liveCoverage, isNotNull, reason: '涂抹中应当有光栅化的示意');
    expect(live.liveRemoves, isFalse);
    final rect = live.liveRect!;
    // 外包 = 折线外扩 (r + 2)：从外包反推示意用的半径
    final rLive = _down.dy - rect.top - 2;
    expect(rLive, closeTo(live.paintRadius, 1e-9));
    // 中线上覆盖率 = 不透明度（流量）；外圈（r 以外）为 0
    final mid = Offset(_down.dx + 40, _down.dy);
    expect(await alphaAt(tester, live.liveCoverage!, rect, mid), closeTo(0.6 * 255, 2));
    expect(await alphaAt(tester, live.liveCoverage!, rect, mid + Offset(0, rLive + 1.5)), 0);
    // 内圈（硬度部分）以外、外圈以内是过渡，不是硬边
    final edge = await alphaAt(tester, live.liveCoverage!, rect, mid + Offset(0, rLive * 0.7));
    expect(edge, inExclusiveRange(10, 150));

    await g.up();
    await tester.pump();
    final s = (c.read(documentProvider).doc!.localById(_localId)!.components.single as BrushComponent)
        .strokes
        .single;
    // 提交的笔画：C 坐标 = 显示 × 2
    expect(s.radius, closeTo(rLive * 2, 1e-9));
    expect(s.hardness, 0.4);
    expect(s.opacity, 0.6);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('擦除、往反相的局部调整里涂：示意让显示的蒙版变少', (tester) async {
    await open(tester, invert: true);
    await tester.pumpWidget(_host(c));
    final g = await tester.startGesture(_down, kind: PointerDeviceKind.touch);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(painter(tester).liveRemoves, isTrue, reason: '反相：涂 = 显示的蒙版变少');
    await g.up();
    await tester.pump();

    c.read(brushSettingsProvider.notifier).setErase(true);
    final g2 = await tester.startGesture(_down, kind: PointerDeviceKind.touch);
    for (var i = 0; i < 4; i++) {
      await g2.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(painter(tester).liveRemoves, isFalse, reason: '反相 + 擦除 = 显示的蒙版变多');
    await g2.up();
    await tester.pump(const Duration(seconds: 1));
  });
}
