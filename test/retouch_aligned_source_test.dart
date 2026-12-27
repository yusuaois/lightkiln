// Sample point of clone and heal with aligned sampling, the default in Photoshop.
//
// The first stroke after sampling fixes the offset between source and target, and every later
// stroke or click uses it. The sample point follows the pointer, also while it is not down, and
// rests at the position matching the end of the last stroke. Sampling again fixes a new offset. The
// sample crosshair is hidden for tools that need no sample point (spot heal, history brush).
//
// Real widgets, gestures and DocumentNotifier. Display coordinates × 2 = C coordinates (no
// geometry).

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/retouch/retouch_overlay.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';

import 'helpers/temp_dir.dart';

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

/// Drags [moves] × 12 px to the right from [down] by touch. Hovering uses a mouse.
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

  /// Deletes the temp folder at the end of the test, still inside the fake clock zone (see
  /// [deleteTempDirIn]).
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });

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
    testWithDir('${tool.name}：取样后每一笔都用第一笔定下的偏移，取样点跟着光标走', (tester) async {
      await open(tester);
      await tester.pumpWidget(_host(c, RetouchOverlay(imageDisplaySize: _size, tool: tool)));

      const sample = Offset(300, 60);
      await _tap(tester, sample); // No source yet: a tap samples.
      expect(c.read(retouchToolProvider).source, _c(sample));

      const down1 = Offset(100, 150);
      await _stroke(tester, down1);
      final o = _c(sample) - _c(down1);
      expect(offsets(), [o]);
      // The sample point rests at the position matching the end, not back at the first sample.
      final end1 = down1 + const Offset(72, 0);
      expect(c.read(retouchToolProvider).source, _c(end1) + o);

      // The second stroke starts elsewhere with the same offset. Unaligned sampling would start
      // again at the first sample point.
      await _stroke(tester, const Offset(40, 250));
      // The same for a click.
      await _tap(tester, const Offset(220, 280));
      expect(offsets(), [o, o, o]);

      // While the pointer is not down, the crosshair follows it (mouse hover) at pointer + offset.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(150, 200));
      await mouse.moveTo(const Offset(160, 210));
      await tester.pump();
      final mark = painter(tester).source!;
      expect(mark.dx, closeTo(160 + o.x / 2, 1e-6));
      expect(mark.dy, closeTo(210 + o.y / 2, 1e-6));
      await mouse.removePointer();

      // Sampling again (the Sample button): the next stroke fixes a new offset from the new sample
      // point.
      c.read(retouchToolProvider.notifier).toggleSampling();
      const sample2 = Offset(20, 20);
      await _tap(tester, sample2);
      const down4 = Offset(200, 100);
      await _stroke(tester, down4);
      expect(offsets().last, _c(sample2) - _c(down4));
      await tester.pump(const Duration(seconds: 1));
    });
  }

  // The aligned offset is stored in C, so the sample point on screen is "pointer in C + offset"
  // mapped back to the screen. With a keystone correction the offset on screen depends on the
  // position. Drawing the crosshair at "pointer + screen offset at the pointer down" would show a
  // wrong place while painting and make it jump at the release.
  for (final tool in [RetouchToolKind.clone, RetouchToolKind.heal]) {
    testWithDir('${tool.name}：带透视的文档上，涂抹中取样十字 = 光标的 C 坐标 + 偏移映回屏幕，松手时不跳', (tester) async {
      await open(tester);
      const doc = EditDocument(
        source: _grid,
        geometry: DocumentGeometry(
          perspective: PerspectiveParams(topLeftX: 0.12, topRightX: -0.12, bottomLeftY: 0.03),
        ),
      );
      c.read(documentProvider.notifier).applyLoaded(doc);
      await tester.pumpWidget(_host(c, RetouchOverlay(imageDisplaySize: _size, tool: tool)));
      final chain = c.read(documentProvider).doc!.chain;
      final view = ViewTransform(outputSize: chain.sizeOf(GeoSpace.output), displaySize: _size);
      Vec2 toC(Offset d) => chain.toCanonical(view.displayToOutput(d))!;
      Offset toScreen(Vec2 p) => view.outputToDisplay(chain.toOutput(p)!);

      const sample = Offset(300, 60);
      await _tap(tester, sample);
      expect(c.read(retouchToolProvider).source, toC(sample));

      // Two strokes: the first after sampling, whose offset is stored only on commit, and one after
      // alignment.
      Vec2? aligned;
      for (final down in const [Offset(80, 230), Offset(150, 120)]) {
        final o = aligned ??= toC(sample) - toC(down);
        final g = await tester.startGesture(down, kind: PointerDeviceKind.touch);
        await tester.pump();
        var cursor = down;
        var maxOld = 0.0;
        final screenOffset = toScreen(toC(down) + o) - down;
        for (var i = 0; i < 8; i++) {
          cursor += const Offset(14, -9);
          await g.moveTo(cursor);
          await tester.pump(const Duration(milliseconds: 8));
          final mark = painter(tester).source!;
          final want = toScreen(toC(cursor) + o);
          expect((mark - want).distance, lessThan(1e-3), reason: '第 $i 步：十字应当在「光标的 C 坐标 + 偏移」映回屏幕的位置');
          maxOld = (cursor + screenOffset - want).distance > maxOld ? (cursor + screenOffset - want).distance : maxOld;
        }
        // The two ways of drawing do differ in this document, otherwise this case would check
        // nothing.
        expect(maxOld, greaterThan(1.0), reason: '「光标 + 落笔时的屏幕偏移」与按 C 映射的位置应当差出一个像素以上');
        final before = painter(tester).source!;
        await g.up();
        await tester.pump();
        expect((painter(tester).source! - before).distance, lessThan(1e-3), reason: '松手时十字不跳');
        expect((offsets().last - o).length, lessThan(1e-3), reason: '写进文档的偏移就是十字用的那一个');
      }
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWithDir('从修复切到污点修复、历史画笔：取样十字不再显示；切回仿制时照常显示', (tester) async {
    await open(tester);
    c.read(retouchToolProvider.notifier).setSource(const Vec2(300, 200));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(50, 50));
    addTearDown(mouse.removePointer);

    Future<Offset?> markWith(RetouchToolKind tool) async {
      // Change the tool at the same position, which reuses the overlay State like the toolbar does.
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
