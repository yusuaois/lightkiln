// 触摸时快速落笔：手指落下后 100 ms 内就开始移动（S8 报告 B1），5c 的新 overlay 版本
//
// 点按识别器的 onTapDown 要等 100 ms 按压超时才触发；触摸在这之前移动超过拖动阈值时，
// 拖动识别器先赢，onTapDown 永远不触发。overlay 必须从 onPanStart 自己开始一笔。
//
// 真实控件、真实手势识别、真实 DocumentNotifier：WidgetTester 合成触摸事件。局部调整画笔
// （LocalMaskOverlay）、预设画笔（减淡）、修饰工具（仿制）各测一遍。判据：笔画提交了，
// 并且从手指落下的位置开始（C 坐标）；落下后停 150 ms 再移动，结果相同；点一下也是一笔；
// 仿制在点击时取样（onTapUp），拖动不会先取样再画。

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/retouch/retouch_overlay.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/sections/local/preset_brush_section.dart';

import 'helpers/temp_dir.dart';

/// overlay 的显示尺寸，与源图同比例：显示坐标 × 2 = C 坐标（没有几何）
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

/// 落点（overlay 坐标）
const _down = Offset(100, 150);

/// 每次移动 12 px，共 10 次：触摸的拖动阈值是 36 px（kPanSlop），第 3 次移动时拖动胜出
const _step = Offset(12, 0);
const _moves = 10;

Future<void> _touchStroke(WidgetTester tester, {int holdMs = 0}) async {
  final g = await tester.startGesture(_down, kind: PointerDeviceKind.touch);
  if (holdMs > 0) await tester.pump(Duration(milliseconds: holdMs));
  for (var i = 0; i < _moves; i++) {
    await g.moveBy(_step);
    await tester.pump(const Duration(milliseconds: 8));
  }
  await g.up();
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Offset at) async {
  final g = await tester.startGesture(at, kind: PointerDeviceKind.touch);
  await g.up();
  await tester.pump();
}

Widget _host(ProviderContainer c, Widget overlay) => UncontrolledProviderScope(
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
    dir = Directory.systemTemp.createTempSync('e4pix_fast_touch_');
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
      // 尽力删除：图片状态可能还在后台尝试解码这张假图片（文件开着）
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  /// 打开一张（假字节的）图，载入 [doc]
  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  EditDocument doc() => c.read(documentProvider).doc!;

  /// 一笔的点（C）应当从落点开始
  void expectStartsAtDown(Stroke s) {
    final first = s.points[0];
    expect(first.x, closeTo(_down.dx * 2, 1e-3));
    expect(first.y, closeTo(_down.dy * 2, 1e-3));
    expect(s.points.length, greaterThan(3));
  }

  group('局部调整画笔', () {
    const localId = NodeId('l_brush');
    final base = EditDocument(
      source: _grid,
      locals: [
        LocalAdjustment(
          id: localId,
          components: const [BrushComponent(id: NodeId('c_brush'))],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
        ),
      ],
    );

    List<Stroke> strokes() =>
        (doc().localById(localId)!.components.single as BrushComponent).strokes;

    for (final hold in [0, 150]) {
      testWithDir('落下后${hold == 0 ? '立即' : '停 $hold ms 再'}移动：一笔从落点开始', (tester) async {
        await open(tester, base);
        c.read(selectedLocalIdProvider.notifier).set(localId);
        await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
        await _touchStroke(tester, holdMs: hold);
        expect(strokes(), hasLength(1));
        expectStartsAtDown(strokes().single);
        // 半径：输出宽度的 3%（默认）÷ 缩放 1，换到 C
        expect(strokes().single.radius, closeTo(0.03 * 800, 1e-6));
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWithDir('点一下也是一笔（一个点）', (tester) async {
      await open(tester, base);
      c.read(selectedLocalIdProvider.notifier).set(localId);
      await tester.pumpWidget(_host(c, const LocalMaskOverlay(imageDisplaySize: _size)));
      await _tap(tester, _down);
      await tester.pump(const Duration(milliseconds: 300));
      expect(strokes(), hasLength(1));
      expect(strokes().single.points.length, 1);
      await tester.pump(const Duration(seconds: 1));
    });
  });

  testWithDir('减淡：第一笔新建减淡局部调整并带着这一笔（一步撤销）；第二笔加到同一项', (tester) async {
    await open(tester, const EditDocument(source: _grid));
    await tester.pumpWidget(
      _host(
        c,
        Consumer(
          builder: (context, ref, _) => LocalMaskOverlay(
            imageDisplaySize: _size,
            presetPlacement: (read) => presetStrokePlacement(read, PresetBrush.dodge),
          ),
        ),
      ),
    );
    final before = c.read(documentProvider).history.length;
    await _touchStroke(tester);
    final l = doc().locals.single;
    expect(l.presetId, BrushToolPreset.dodgeId);
    expect(l.paramValues!.valueOf('exposure'), greaterThan(0));
    expect(l.components.whereType<LuminanceRangeComponent>(), hasLength(1));
    final brush = l.components.whereType<BrushComponent>().single;
    expectStartsAtDown(brush.strokes.single);
    expect(c.read(documentProvider).history.length, before + 1, reason: '新建和第一笔是同一次编辑');

    await _touchStroke(tester, holdMs: 150);
    expect(doc().locals, hasLength(1));
    expect(doc().locals.single.components.whereType<BrushComponent>().single.strokes, hasLength(2));
    await tester.pump(const Duration(seconds: 1));
  });

  group('仿制', () {
    testWithDir('点击取样（onTapUp），之后快速拖动画一笔：偏移 = 源点 − 落点', (tester) async {
      await open(tester, const EditDocument(source: _grid));
      await tester.pumpWidget(
        _host(c, const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)),
      );
      // 还没有源点：点一下就是取样，不画
      await _tap(tester, const Offset(300, 60));
      expect(c.read(retouchToolProvider).source, const Vec2(600, 120));
      expect(doc().retouchStrokes, isEmpty);

      await _touchStroke(tester);
      final s = doc().retouchStrokes.single;
      expect(s.toolId, 'clone');
      expectStartsAtDown(s.stroke);
      expect((s.data as OffsetToolData).offset, const Vec2(600 - 200, 120 - 300));
      await tester.pump(const Duration(seconds: 1));
    });

    testWithDir('取样按钮打开时拖动只取样（取在落点），不画', (tester) async {
      await open(tester, const EditDocument(source: _grid));
      await tester.pumpWidget(
        _host(c, const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)),
      );
      c.read(retouchToolProvider.notifier).setSource(const Vec2(10, 10));
      c.read(retouchToolProvider.notifier).toggleSampling();
      await _touchStroke(tester);
      expect(doc().retouchStrokes, isEmpty);
      expect(c.read(retouchToolProvider).source, Vec2(_down.dx * 2, _down.dy * 2));
      expect(c.read(retouchToolProvider).sampling, isFalse);
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
