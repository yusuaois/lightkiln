// 画笔光标的笔尖（7d）：透视、镜头校正下光标画的是笔尖在显示坐标里的真实形状。判据：光标的外框与在这一处点一下
// 实际画出来的那个点（提交进文档的一笔，蒙版的冷渲染，输出 LOD 0）的外包，四条边各相差 ≤ 1 个输出像素。经过真实的
// 局部调整 overlay：C 里的半径按笔的设置、缩放和光标处的局部尺度算，与提交的那一笔是同一个算法。另外核对：同一处
// 按原来的画法（显示坐标里半径不变的圆）差得出 1 px 以上（这几种几何下形状确实不是圆）；定义域外不画光标。
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/widgets/preview/brush_cursor.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/render_helpers.dart';
import 'helpers/viewport_harness.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_cursor');
const _compId = NodeId('c_cursor');

final _geometries = <String, DocumentGeometry>{
  '透视': const DocumentGeometry(
    perspective: PerspectiveParams(topLeftX: 0.2, topRightX: -0.2, topLeftY: 0.08, topRightY: 0.08),
  ),
  '镜头校正': const DocumentGeometry(
    lens: LensCorrectionParams(enabled: true, distortionEnabled: true, distortionK1: -0.18, distortionK2: 0.03),
  ),
};

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_brush_cursor_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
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

  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  Widget host(Widget overlay) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(size: _size, child: overlay),
        ),
      ),
    ),
  );

  LocalMaskOverlayPainter painterOf(WidgetTester tester) =>
      tester
              .widget<CustomPaint>(
                find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)).last,
              )
              .painter!
          as LocalMaskOverlayPainter;

  /// [d] 里这个局部调整的蒙版（输出 LOD 0）上覆盖率不为 0 的像素的外包（输出像素；像素 (i, j) 占 [i, i+1)）
  Future<Rect?> dotBounds(WidgetTester tester, EditDocument d) async => (await tester.runAsync<Rect?>(() async {
    final shaders = await loadShaderRegistry();
    final rec = ui.PictureRecorder();
    Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 800, 600), Paint()..color = const Color(0xFF808080));
    final src = await rec.endRecording().toImage(800, 600);
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.maskView,
        maskLocal: _localId,
        source: CanonicalSource(src, d.source),
        outputLod: 0,
      ),
    );
    try {
      final w = r.image.width, h = r.image.height;
      final px = await pixelsOf(r.image);
      var l = w, t = h, rt = -1, b = -1;
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          if (px[(y * w + x) * 4 + 3] == 0) continue;
          l = math.min(l, x);
          t = math.min(t, y);
          rt = math.max(rt, x);
          b = math.max(b, y);
        }
      }
      return rt < 0 ? null : Rect.fromLTRB(l.toDouble(), t.toDouble(), rt + 1.0, b + 1.0);
    } finally {
      r.dispose();
      src.dispose();
    }
  }));

  for (final e in _geometries.entries) {
    testWidgets('光标的外框与这一处点出来的点的外包相差 ≤ 1 px（${e.key}）', (tester) async {
      final doc = EditDocument(
        source: _grid,
        geometry: e.value,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [BrushComponent(id: _compId)],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      );
      await open(tester, doc);
      c.read(selectedLocalIdProvider.notifier).set(_localId);
      c.read(maskOverlayVisibleProvider.notifier).set(false);
      c.read(brushSettingsProvider.notifier)
        ..setRadius(0.06)
        ..setHardness(0.7);
      await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(10, 10));
      addTearDown(mouse.removePointer);

      // 靠近一角（几何把那里压扁 / 拉长得最多）、一处靠中间
      for (final at in const [Offset(70, 60), Offset(330, 230), Offset(200, 150)]) {
        await mouse.moveTo(at + const Offset(1, 0));
        await mouse.moveTo(at);
        await tester.pump();
        final painter = painterOf(tester);
        final tip = painter.tip;
        expect(tip, isNotNull, reason: '${e.key} $at：光标应当有笔尖');
        final view = painter.view;
        Rect toOut(Rect r) {
          final a = view.displayToOutput(r.topLeft), b = view.displayToOutput(r.bottomRight);
          return Rect.fromLTRB(a.x, a.y, b.x, b.y);
        }

        final cursor = toOut(tip!.bounds);
        // 原来的画法：显示坐标里以光标为圆心、半径 paintRadius 的圆
        final circle = toOut(Rect.fromCircle(center: at, radius: painter.paintRadius));

        // 在这里点一下：提交进文档的那一笔就是这个点
        final before = c.read(documentProvider).doc!;
        await mouse.down(at);
        await tester.pump();
        await mouse.up();
        await tester.pump();
        final after = c.read(documentProvider).doc!;
        final comp = after.localById(_localId)!.componentById(_compId) as BrushComponent;
        expect(comp.strokes.length, (before.localById(_localId)!.componentById(_compId) as BrushComponent).strokes.length + 1);
        final dot = await dotBounds(tester, after.updateLocal(
          _localId,
          (l) => l.updateComponent(_compId, (_) => comp.copyWith(strokes: [comp.strokes.last])),
        ));
        expect(dot, isNotNull, reason: '${e.key} $at：点出来的点没有画出来');
        double worst(Rect a, Rect b) => [
          (a.left - b.left).abs(),
          (a.top - b.top).abs(),
          (a.right - b.right).abs(),
          (a.bottom - b.bottom).abs(),
        ].reduce(math.max);
        final err = worst(cursor, dot!), old = worst(circle, dot);
        debugPrint('${e.key} $at：点 $dot，光标 $cursor（差 ${err.toStringAsFixed(2)}），原来的圆 $circle（差 ${old.toStringAsFixed(2)}）');
        expect(err, lessThanOrEqualTo(1.0), reason: '${e.key} $at：光标的外框 $cursor 与点的外包 $dot 差 $err px');
        if (at != const Offset(200, 150)) {
          expect(old, greaterThan(1.0), reason: '${e.key} $at：这里的形状应当不是圆（原来的圆只差 $old px）');
        }
      }
      // 提交之后的去抖（存 sidecar 等）走完
      await tester.pump(const Duration(seconds: 1));
    });
  }

  test('定义域外不画：圆心没有像时没有笔尖；圆上一部分没有像时只画有像的那几段', () {
    final chain = const EditDocument(
      source: _grid,
      geometry: DocumentGeometry(
        perspective: PerspectiveParams(topLeftX: 0.45, topRightX: -0.45, topLeftY: 0.3, topRightY: 0.3),
      ),
    ).chain;
    final view = ViewTransform(displaySize: _size, outputSize: chain.sizeOf(GeoSpace.output));
    Vec2? none, edge;
    for (var y = -6000.0; y <= 6000 && (none == null || edge == null); y += 50) {
      for (var x = -6000.0; x <= 6000 && (none == null || edge == null); x += 50) {
        final c0 = Vec2(x, y);
        if (chain.toOutput(c0) == null) {
          none ??= c0;
        } else if (edge == null && chain.toOutput(Vec2(x, y - 50)) == null) {
          edge = c0;
        }
      }
    }
    expect(none, isNotNull, reason: '这份几何下找不到没有像的 C 点');
    expect(BrushTip.of(chain, view, none!, 40, 0.7), isNull, reason: '圆心没有像：不画');
    if (edge != null) {
      final tip = BrushTip.of(chain, view, edge, 80, 0.7);
      expect(tip, isNotNull, reason: '圆心有像：画有像的那几段');
      expect(tip!.outer, isNotNull);
    }
  });
}
