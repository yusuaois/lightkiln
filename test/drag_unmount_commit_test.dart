// 拖动中控件被卸载（阶段 6 审查的收尾，第 1 项）
//
// 手机上一根手指按着滑块、另一根手指切标签页：滑块被移出控件树，Slider 不调 onChangeEnd。
// 「正在拖动」的标志只在 onChangeEnd 里复位，于是留在 true：事务一直开着，修改不进历史、不写
// sidecar，直方图冻结，预加载不开始，tile 一直画粗一层。渐变手柄、裁剪框、曲线是同样的写法。
//
// 真实控件、真实手势识别、真实 DocumentNotifier 和 sidecar 写入。判据：控件被移除之后标志回到
// false、事务结束、这次修改在历史里、写回了这张图并且保存到了磁盘。
// 另外两道保险：应用进后台时开着的事务先提交；事务开着时切图，修改提交到原来那张图上。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/services/export/sidecar_service.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/app/app_exit_guard.dart';
import 'package:e4pix/widgets/develop/sections/light/curve_section.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/tracked_slider.dart';
import 'package:e4pix/widgets/preview/crop_overlay.dart';

import 'helpers/temp_dir.dart';

/// overlay 的显示尺寸，与源图同比例：显示坐标 × 2 = C 坐标（没有几何）
const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// 测试的最后（还在假时钟区里）删掉临时目录（[deleteTempDirIn]）
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });

  setUp(() async {
    // 自动保存开着：要看到修改真的写到了磁盘
    SharedPreferences.setMockInitialValues({});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_drag_unmount_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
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

  /// 导入并选中一张（假字节的）图
  Future<String> open(WidgetTester tester, String name, {EditDocument? doc}) async {
    final path = p.join(dir.path, name);
    await tester.runAsync(() async {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
    if (doc != null) c.read(documentProvider.notifier).applyLoaded(doc);
    return path;
  }

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  DocumentState st() => c.read(documentProvider);
  bool dragging() => c.read(isUserDraggingSliderProvider);
  EditDocument Function(EditDocument) setExposure(double v) =>
      (d) => d.copyWith(develop: d.develop.copyWith(exposure: v));

  /// 等 sidecar 的写入全部完成。写入可能是在假时钟的区里开始的（应用进后台时 AppExitGuard 立即写盘）：它后面的
  /// 步骤排在假时钟区的微任务里，要 pump 才走；文件读写是真实的异步，要 runAsync 才走。所以两边轮流推进
  /// （pump 不带时长：假时钟不动）。只在 runAsync 里等的话，等的是一个永远走不下去的写入
  Future<void> settled(WidgetTester tester) async {
    var done = false;
    c.read(sidecarSyncProvider.notifier).settle().then((_) => done = true);
    while (!done) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
  }

  /// 等写入完成，读磁盘上的 sidecar
  Future<Map<String, dynamic>?> onDisk(WidgetTester tester, String path) async {
    await settled(tester);
    final f = File(SidecarService.sidecarPath(path));
    return f.existsSync() ? jsonDecode(f.readAsStringSync()) as Map<String, dynamic> : null;
  }

  /// [show] 为 false 时把 [child] 从树上拿掉
  Widget host(ValueNotifier<bool> show, Widget child) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: _size,
            child: ValueListenableBuilder<bool>(
              valueListenable: show,
              builder: (_, v, _) => v ? child : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    ),
  );

  /// 卸载之后：标志复位、事务结束、多了一条历史、写回了这张图
  void expectCommitted(String path, {required int historyBefore}) {
    expect(dragging(), isFalse, reason: '控件卸载之后「正在拖动」要复位');
    expect(st().inTransaction, isFalse, reason: '事务要提交');
    expect(st().history, hasLength(historyBefore + 1), reason: '这次修改要进历史');
    expect(
      identical(c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document, st().doc),
      isTrue,
      reason: '提交的文档要写回这张图',
    );
  }

  testWithDir('滑块：拖动中被移出控件树，标志复位、修改进历史并保存', (tester) async {
    final path = await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(
      host(
        show,
        Consumer(
          builder: (context, ref, _) => TrackedSlider(
            value: ref.watch(documentProvider.select((s) => s.doc?.develop.exposure ?? 0)),
            min: -5,
            max: 5,
            onChanged: (v) => ref.read(documentProvider.notifier).edit(setExposure(v)),
          ),
        ),
      ),
    );
    final g = await tester.startGesture(tester.getCenter(find.byType(Slider)));
    await tester.pump();
    await g.moveBy(const Offset(60, 0));
    await tester.pump();
    expect(dragging(), isTrue);
    expect(st().inTransaction, isTrue);
    final dragged = st().doc!.develop.exposure;
    expect(dragged, greaterThan(0.5));
    expect(st().history, hasLength(1), reason: '拖动中只是预览');

    // 另一根手指切了标签页：滑块没了，手指还没抬
    show.value = false;
    await tester.pump();
    await tester.pump();

    expectCommitted(path, historyBefore: 1);
    expect(st().doc!.develop.exposure, dragged);
    final disk = await onDisk(tester, path);
    expect(disk, isNotNull, reason: '提交之后安排了保存');
    expect(((disk!['document'] as Map)['develop'] as Map)['exposure'], dragged);

    await g.up();
    await tester.pump();
    expect(dragging(), isFalse);
    expect(st().history, hasLength(2));
  });

  testWithDir('滑块：正常松手仍然只提交一次', (tester) async {
    await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(
      host(
        show,
        Consumer(
          builder: (context, ref, _) => TrackedSlider(
            value: ref.watch(documentProvider.select((s) => s.doc?.develop.exposure ?? 0)),
            min: -5,
            max: 5,
            onChanged: (v) => ref.read(documentProvider.notifier).edit(setExposure(v)),
          ),
        ),
      ),
    );
    final g = await tester.startGesture(tester.getCenter(find.byType(Slider)));
    await tester.pump();
    await g.moveBy(const Offset(60, 0));
    await tester.pump();
    await g.up();
    await tester.pump();
    expect(dragging(), isFalse);
    expect(st().history, hasLength(2));
    // 松手之后再卸载：不应再动标志（别的控件可能正在拖）
    c.read(isUserDraggingSliderProvider.notifier).set(true);
    show.value = false;
    await tester.pump();
    await tester.pump();
    expect(dragging(), isTrue, reason: '没有在拖的滑块卸载时不碰别人设的标志');
    c.read(isUserDraggingSliderProvider.notifier).set(false);
    await tester.runAsync(() => c.read(sidecarSyncProvider.notifier).settle());
  });

  testWithDir('两个把手的滑块：拖动中被移出控件树，标志复位、修改进历史并保存', (tester) async {
    const localId = NodeId('l_lum'), compId = NodeId('c_lum');
    final base = EditDocument(
      source: _grid,
      locals: [
        LocalAdjustment(
          id: localId,
          components: const [
            LuminanceRangeComponent(id: compId, curve: LumCustomCurve(lo: 0.3, hi: 0.5)),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
        ),
      ],
    );
    final path = await open(tester, 'a.jpg', doc: base);
    final before = st().history.length;
    LumCustomCurve curve() =>
        (st().doc!.localById(localId)!.componentById(compId)! as LuminanceRangeComponent).curve as LumCustomCurve;
    final show = ValueNotifier(true);
    await tester.pumpWidget(
      host(
        show,
        Consumer(
          builder: (context, ref, _) {
            ref.watch(documentProvider);
            final now = curve();
            return TrackedRangeSlider(
              values: RangeValues(now.lo, now.hi),
              feather: now.feather,
              onChanged: (v) => ref.read(documentProvider.notifier).edit(
                (d) => d.updateLocal(
                  localId,
                  (l) => l.updateComponent(
                    compId,
                    (x) => (x as LuminanceRangeComponent).copyWith(
                      curve: LumCustomCurve(lo: v.start, hi: v.end, feather: now.feather),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    // 按住右边的把手往右拖
    final box = tester.getRect(find.byType(RangeSlider));
    final g = await tester.startGesture(Offset(box.left + 16 + 0.5 * (box.width - 32), box.center.dy));
    await tester.pump();
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    await g.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(dragging(), isTrue);
    expect(st().inTransaction, isTrue);
    final dragged = curve();
    expect(dragged.lo, 0.3);
    expect(dragged.hi, greaterThan(0.6));
    expect(st().history, hasLength(before), reason: '拖动中只是预览');

    show.value = false;
    await tester.pump();
    await tester.pump();

    expectCommitted(path, historyBefore: before);
    expect(curve(), dragged);
    expect(await onDisk(tester, path), isNotNull, reason: '提交之后安排了保存');

    await g.up();
    await tester.pump();
    expect(dragging(), isFalse);
    expect(st().history, hasLength(before + 1));
  });

  testWithDir('渐变手柄：拖动中 overlay 被移出控件树，标志复位、修改进历史并保存', (tester) async {
    const localId = NodeId('l_grad');
    const compId = NodeId('c_grad');
    final base = EditDocument(
      source: _grid,
      locals: [
        LocalAdjustment(
          id: localId,
          components: const [
            LinearGradientComponent(id: compId, start: Vec2(200, 300), end: Vec2(600, 300)),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
        ),
      ],
    );
    final path = await open(tester, 'a.jpg', doc: base);
    c.read(selectedLocalIdProvider.notifier).set(localId);
    final before = st().history.length;
    final show = ValueNotifier(true);
    await tester.pumpWidget(host(show, const LocalMaskOverlay(imageDisplaySize: _size)));

    // 起点手柄在显示坐标 (100, 150)
    final g = await tester.startGesture(const Offset(100, 150));
    await tester.pump(const Duration(milliseconds: 20));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(0, 10));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(dragging(), isTrue);
    expect(st().inTransaction, isTrue);
    LinearGradientComponent grad() =>
        st().doc!.localById(localId)!.componentById(compId)! as LinearGradientComponent;
    final moved = grad().start;
    expect(moved.y, greaterThan(350));

    show.value = false;
    await tester.pump();
    await tester.pump();

    expectCommitted(path, historyBefore: before);
    expect(grad().start, moved);
    expect(await onDisk(tester, path), isNotNull, reason: '提交之后安排了保存');

    await g.up();
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('裁剪框：拖动中 overlay 被移出控件树，标志复位，之后的修改照常提交', (tester) async {
    final path = await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(host(show, const CropOverlay(imageDisplaySize: _size)));

    final g = await tester.startGesture(const Offset(200, 150));
    await tester.pump(const Duration(milliseconds: 20));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(10, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    expect(dragging(), isTrue);

    show.value = false;
    await tester.pump();
    await tester.pump();
    expect(dragging(), isFalse, reason: '控件卸载之后「正在拖动」要复位');

    // 标志留在 true 的后果：下一次滑块类的修改开一个没有人提交的事务
    docs().edit(setExposure(0.7));
    expect(st().inTransaction, isFalse);
    expect(st().history, hasLength(2));
    expect((await onDisk(tester, path)), isNotNull);

    await g.up();
    await tester.pump();
  });

  testWithDir('曲线：拖动中面板被移出控件树，事务提交、修改进历史并保存', (tester) async {
    final path = await open(tester, 'a.jpg');
    final show = ValueNotifier(true);
    await tester.pumpWidget(host(show, const CurveSection()));

    // 按住右上角的那个点往下拖
    final canvas = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CurvePainter);
    final g = await tester.startGesture(
      tester.getTopRight(canvas) + const Offset(-4, 4),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 20));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(0, 8));
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(st().inTransaction, isTrue);

    show.value = false;
    await tester.pump();
    await tester.pump();

    expect(st().inTransaction, isFalse, reason: '事务要提交');
    expect(st().history, hasLength(2));
    expect(identical(c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document, st().doc), isTrue);
    expect(await onDisk(tester, path), isNotNull);

    await g.up();
    await tester.pump(const Duration(seconds: 1));
  });

  group('保险', () {
    for (final state in [AppLifecycleState.paused, AppLifecycleState.detached]) {
      testWithDir('应用进后台（${state.name}）：开着的事务先提交，标志复位', (tester) async {
        final path = await open(tester, 'a.jpg');
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: c,
            child: const MaterialApp(home: AppExitGuard(child: SizedBox.shrink())),
          ),
        );
        c.read(isUserDraggingSliderProvider.notifier).set(true);
        docs().edit(setExposure(0.4));
        expect(st().inTransaction, isTrue);

        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();

        expect(dragging(), isFalse);
        expect(st().inTransaction, isFalse);
        expect(st().history, hasLength(2));
        expect(st().doc!.develop.exposure, 0.4);
        final disk = await onDisk(tester, path);
        expect(((disk!['document'] as Map)['develop'] as Map)['exposure'], 0.4);

        // 不经过标志、直接 begin 的事务（曲线）也一样
        docs().begin();
        docs().preview(setExposure(0.9));
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
        expect(st().inTransaction, isFalse);
        expect(st().history, hasLength(3));
        await settled(tester);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      });
    }

    testWithDir('事务开着时切图：修改提交到原来那张图上并保存，新图不带着事务', (tester) async {
      // 一起导入：导入会选中新导入的第一张（a）
      final a = p.join(dir.path, 'a.jpg'), bPath = p.join(dir.path, 'b.jpg');
      await tester.runAsync(() async {
        File(a).writeAsBytesSync([0, 1, 2, 3]);
        File(bPath).writeAsBytesSync([0, 1, 2, 3]);
        await c.read(shotsNotifierProvider.notifier).addFiles([a, bPath]);
      });
      expect(st().path, a);
      c.read(isUserDraggingSliderProvider.notifier).set(true);
      docs().edit(setExposure(0.6));
      expect(st().inTransaction, isTrue);

      c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(bPath)!);

      expect(st().path, bPath);
      expect(st().inTransaction, isFalse);
      expect(st().doc!.develop.exposure, 0, reason: '新图不带着上一张的修改');
      final shotA = c.read(shotsNotifierProvider.notifier).shotByPath(a)!;
      expect(shotA.document!.develop.exposure, 0.6, reason: '修改提交到了原来那张图上');
      expect(shotA.document!.revision, 1);
      final disk = await onDisk(tester, a);
      expect(((disk!['document'] as Map)['develop'] as Map)['exposure'], 0.6);

      // 手指还按着滑块（标志仍是 true）：剩下的拖动不写到新图上
      expect(dragging(), isTrue);
      docs().edit(setExposure(0.2));
      expect(st().inTransaction, isFalse);
      c.read(isUserDraggingSliderProvider.notifier).set(false);
      expect(st().history, hasLength(1));
      expect(st().doc!.develop.exposure, 0);
      await tester.runAsync(() => c.read(sidecarSyncProvider.notifier).settle());
      // Riverpod 在切图时排的零延时刷新
      await tester.pump(const Duration(milliseconds: 1));
    });
  });
}
