// 仿制 / 修复的取样点（5c 手测 C1 / C2 / C3 → C4）。
//
// 「对齐」取样（PS 的默认方式，v1 的行为）：
// 取样后的第一笔定下源与目标的偏移，之后每一笔（拖动、单击）都用这个偏移；取样点跟着光标走
// （不按下时也显示），一笔结束后停在终点对应的位置；重新取样后重新定偏移。
// 切到不需要取样的工具（污点修复、历史画笔）时不显示取样十字。
//
// 真实控件、真实手势、真实 DocumentNotifier（与 overlay_fast_touch_test 同一套搭法）。
// 显示坐标 × 2 = C 坐标（没有几何）。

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

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);

Vec2 _c(Offset d) => Vec2(d.dx * 2, d.dy * 2);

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

/// 从 [down] 向右拖 [moves] × 12 px（触摸；悬停另用鼠标）
Future<void> _stroke(WidgetTester tester, Offset down, {int moves = 6}) async {
  final g = await tester.startGesture(down, kind: PointerDeviceKind.touch);
  for (var i = 0; i < moves; i++) {
    await g.moveBy(const Offset(12, 0));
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

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_aligned_');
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

  Future<void> open(WidgetTester tester) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: _grid));
  }

  List<Vec2> offsets() => [
    for (final s in c.read(documentProvider).doc!.retouchStrokes) (s.data as OffsetToolData).offset,
  ];

  RetouchOverlayPainter painter(WidgetTester tester) =>
      tester
              .widget<CustomPaint>(
                find.descendant(of: find.byType(RetouchOverlay), matching: find.byType(CustomPaint)),
              )
              .painter!
          as RetouchOverlayPainter;

  for (final tool in [RetouchToolKind.clone, RetouchToolKind.heal]) {
    testWidgets('${tool.name}：取样后每一笔都用第一笔定下的偏移，取样点跟着光标走', (tester) async {
      await open(tester);
      await tester.pumpWidget(_host(c, RetouchOverlay(imageDisplaySize: _size, tool: tool)));

      const sample = Offset(300, 60);
      await _tap(tester, sample); // 还没有源点：点一下是取样
      expect(c.read(retouchToolProvider).source, _c(sample));

      const down1 = Offset(100, 150);
      await _stroke(tester, down1);
      final o = _c(sample) - _c(down1);
      expect(offsets(), [o]);
      // 取样点停在终点对应的位置（不回到最初的取样处）
      final end1 = down1 + const Offset(72, 0);
      expect(c.read(retouchToolProvider).source, _c(end1) + o);

      // 第二笔从别处开始：偏移不变（不对齐时会从最初的取样点重新开始）
      await _stroke(tester, const Offset(40, 250));
      // 单击也一样
      await _tap(tester, const Offset(220, 280));
      expect(offsets(), [o, o, o]);

      // 不按下时取样十字跟着光标（鼠标悬停），位置 = 光标 + 偏移
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(150, 200));
      await mouse.moveTo(const Offset(160, 210));
      await tester.pump();
      final mark = painter(tester).source!;
      expect(mark.dx, closeTo(160 + o.x / 2, 1e-6));
      expect(mark.dy, closeTo(210 + o.y / 2, 1e-6));
      await mouse.removePointer();

      // 重新取样（「取样」按钮）：下一笔按新的取样点重新定偏移
      c.read(retouchToolProvider.notifier).toggleSampling();
      const sample2 = Offset(20, 20);
      await _tap(tester, sample2);
      const down4 = Offset(200, 100);
      await _stroke(tester, down4);
      expect(offsets().last, _c(sample2) - _c(down4));
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets('从修复切到污点修复、历史画笔：取样十字不再显示；切回仿制时照常显示', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(300, 200));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(50, 50));
    addTearDown(mouse.removePointer);

    Future<Offset?> markWith(RetouchToolKind tool) async {
      // 同一个位置换 tool：overlay 的 State 复用（与切换工具栏时相同）
      await tester.pumpWidget(_host(c, RetouchOverlay(imageDisplaySize: _size, tool: tool)));
      await mouse.moveTo(const Offset(60, 60));
      await tester.pump();
      return painter(tester).source;
    }

    expect(await markWith(RetouchToolKind.heal), const Offset(150, 100));
    expect(await markWith(RetouchToolKind.spotHeal), isNull);
    expect(await markWith(RetouchToolKind.history), isNull);
    expect(await markWith(RetouchToolKind.clone), const Offset(150, 100));
  });

  test('状态：重新取样清掉对齐偏移；没有取样点时没有偏移', () {
    final n = c.read(retouchToolProvider.notifier);
    expect(n.offsetForStroke(const Vec2(1, 1)), isNull);
    n.setSource(const Vec2(10, 10));
    expect(n.offsetForStroke(const Vec2(100, 100)), const Vec2(-90, -90));
    expect(n.offsetForStroke(const Vec2(500, 0)), const Vec2(-90, -90));
    n.strokeEnded(const Vec2(510, 0));
    expect(c.read(retouchToolProvider).source, const Vec2(420, -90));
    expect(c.read(retouchToolProvider).sourceFor(const Vec2(0, 0)), const Vec2(-90, -90));
    n.setSource(const Vec2(5, 5));
    expect(c.read(retouchToolProvider).alignedOffset, isNull);
    expect(c.read(retouchToolProvider).sourceFor(const Vec2(0, 0)), const Vec2(5, 5));
    expect(n.offsetForStroke(const Vec2(0, 5)), const Vec2(5, 0));
  });
}
