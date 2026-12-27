// Gradient handles: the hit radius is fixed on screen (22 logical pixels for a finger, 10 for mouse
// and pen), whatever the zoom. During a drag the handle is drawn at the pointer without waiting for
// the document, which is throttled to 33 ms.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/fake_viewport.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_grad');
const _compId = NodeId('c_grad');

/// Ends of the gradient in C. Display coordinates (local to the overlay) are half of that, because
/// the 800×600 source is shown at 400×300 without geometry. The start is at (100, 100).
const _start = Vec2(200, 200), _end = Vec2(600, 200);

/// Center of the 400×300 viewport. The start handle is always here on screen, since the view is
/// panned to keep it centered when zooming.
const _center = Offset(200, 150);

Widget _host(ProviderContainer c, TransformationController tc) => UncontrolledProviderScope(
  container: c,
  child: MaterialApp(
    home: Scaffold(
      body: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 400,
          height: 300,
          child: InteractiveViewer(
            transformationController: tc,
            maxScale: 8,
            panEnabled: false,
            scaleEnabled: false,
            child: const LocalMaskOverlay(imageDisplaySize: _size),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_handle_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        viewportRenderProvider.overrideWith(FakeViewport.new),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    c.listen(debouncedDocumentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  Future<void> open(WidgetTester tester, double zoom) async {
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
            components: const [LinearGradientComponent(id: _compId, start: _start, end: _end)],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(_localId);
    c.read(zoomScaleProvider.notifier).set(zoom);
    c.read(debouncedDocumentProvider);
    // The start handle, at (100, 100) in the overlay, lands on the center of the viewport after
    // zooming.
    final tc = TransformationController(
      Matrix4.diagonal3Values(zoom, zoom, 1)..setTranslationRaw(_center.dx - 100 * zoom, _center.dy - 100 * zoom, 0),
    );
    addTearDown(tc.dispose);
    await tester.pumpWidget(_host(c, tc));
    await tester.pump();
  }

  Offset viewOrigin(WidgetTester tester) => tester.getTopLeft(find.byType(InteractiveViewer));

  LinearGradientComponent docComponent() =>
      c.read(documentProvider).doc!.localById(_localId)!.componentById(_compId)! as LinearGradientComponent;

  LocalMaskOverlayPainter painter(WidgetTester tester) =>
      tester
              .widget<CustomPaint>(find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)))
              .painter!
          as LocalMaskOverlayPainter;

  /// Presses [d] logical screen pixels to the left of the start handle, on the extension of the
  /// gradient and not on its line, and drags down. Returns whether the start moved, then puts it
  /// back.
  Future<bool> hits(WidgetTester tester, double d, PointerDeviceKind kind) async {
    final g = await tester.startGesture(viewOrigin(tester) + _center - Offset(d, 0), kind: kind);
    await tester.pump();
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(0, 10));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await g.up();
    await tester.pump(const Duration(milliseconds: 100));
    final moved = docComponent().start != _start;
    c.read(documentProvider.notifier).apply(
      (doc) => doc.updateLocal(
        _localId,
        (l) => l.updateComponent(_compId, (_) => const LinearGradientComponent(id: _compId, start: _start, end: _end)),
      ),
      labelKeys: const ['local'],
    );
    await tester.pump(const Duration(milliseconds: 400));
    return moved;
  }

  for (final (kind, r) in [
    (PointerDeviceKind.touch, LocalMaskOverlay.kHandleHitTouch),
    (PointerDeviceKind.mouse, LocalMaskOverlay.kHandleHitPointer),
    (PointerDeviceKind.stylus, LocalMaskOverlay.kHandleHitPointer),
  ]) {
    for (final zoom in const [1.0, 8.0]) {
      testWidgets('命中半径在屏幕上是 $r 逻辑像素（${kind.name}，缩放 $zoom 倍）', (tester) async {
        await open(tester, zoom);
        expect(await hits(tester, r - 2, kind), isTrue, reason: '屏幕上离手柄 ${r - 2} px：应当点中');
        expect(await hits(tester, r + 2, kind), isFalse, reason: '屏幕上离手柄 ${r + 2} px：不该点中');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 400));
      });
    }
  }

  testWidgets('点在空白处（离手柄比命中半径远）：取消选中', (tester) async {
    await open(tester, 1.0);
    expect(c.read(selectedLocalIdProvider), _localId);
    final g = await tester.startGesture(
      viewOrigin(tester) + _center - const Offset(LocalMaskOverlay.kHandleHitTouch + 20, 0),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump();
    await g.up();
    await tester.pump(const Duration(milliseconds: 400));
    expect(c.read(selectedLocalIdProvider), isNull, reason: '点在空白处应当取消选中');
    expect(docComponent().start, _start, reason: '手柄没有动');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  group('拖着手柄的时候这一项有了画笔：这一次照常拖完，之后才是画布', () {
    const brush = BrushComponent(id: NodeId('c_brush'));

    /// Drags down by 30 from the start handle, runs [then], drags another 30 and releases.
    Future<void> dragAcross(WidgetTester tester, {VoidCallback? then}) async {
      final g = await tester.startGesture(viewOrigin(tester) + _center, kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 6; i++) {
        await g.moveBy(const Offset(0, 10));
        await tester.pump(const Duration(milliseconds: 20));
        expect(c.read(isUserDraggingSliderProvider), isTrue);
        if (i == 2) then?.call();
      }
      await g.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(c.read(isUserDraggingSliderProvider), isFalse);
      // 60 on screen = 120 in C.
      expect(docComponent().start, _start + const Vec2(0, 120));
      expect(FakeViewport.of(c).log, isNot(contains('start')));

      final stroke = await tester.startGesture(viewOrigin(tester) + const Offset(300, 250), kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(FakeViewport.of(c).log, contains('start'));
      await stroke.cancel();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('另一根手指加上的', (tester) async {
      await open(tester, 1.0);
      await dragAcross(
        tester,
        then: () => c.read(documentProvider.notifier).apply(
          (doc) => doc.updateLocal(_localId, (l) => l.addComponent(brush)),
          labelKeys: const ['local'],
        ),
      );
    });

    testWidgets('原来就有，只是拖的时候才选中它', (tester) async {
      await open(tester, 1.0);
      c.read(documentProvider.notifier).applyLoaded(
        c.read(documentProvider).doc!.updateLocal(_localId, (l) => l.addComponent(brush)),
      );
      c.read(selectedLocalIdProvider.notifier).set(null);
      await tester.pump(const Duration(milliseconds: 100));
      await dragAcross(tester);
      expect(c.read(selectedLocalIdProvider), _localId);
    });
  });

  for (final zoom in const [1.0, 8.0]) {
    testWidgets('拖动中手柄画在指针那里，不等节流后的文档（缩放 $zoom 倍）', (tester) async {
      await open(tester, zoom);
      final o = viewOrigin(tester);
      var pos = o + _center;
      final g = await tester.startGesture(pos, kind: PointerDeviceKind.touch);
      await tester.pump();
      // Exceed the drag threshold first to start the drag.
      pos += const Offset(0, 30);
      await g.moveTo(pos);
      await tester.pump(const Duration(milliseconds: 50));
      var stale = 0;
      for (var i = 0; i < 5; i++) {
        pos += const Offset(3, 7);
        await g.moveTo(pos);
        // No time passes, so the throttled document has usually not arrived, yet the handle is
        // already at the pointer.
        await tester.pump();
        final shown = painter(tester).locals.single.componentById(_compId)! as LinearGradientComponent;
        // Screen → overlay: subtract the pan of the viewport and divide by the zoom. Overlay → C:
        // multiply by 2.
        final local = Offset(
          (pos.dx - o.dx - (_center.dx - 100 * zoom)) / zoom,
          (pos.dy - o.dy - (_center.dy - 100 * zoom)) / zoom,
        );
        expect(shown.start.x, closeTo(local.dx * 2, 1e-6), reason: '第 ${i + 1} 次移动：手柄不在指针那里');
        expect(shown.start.y, closeTo(local.dy * 2, 1e-6), reason: '第 ${i + 1} 次移动：手柄不在指针那里');
        final throttled = c.read(debouncedDocumentProvider)!.localById(_localId)!.componentById(_compId)!;
        if (!identical(throttled, shown)) stale++;
      }
      expect(stale, greaterThan(0), reason: '这个用例要量的是「节流后的文档还没到」的那几刻');
      await g.up();
      await tester.pump(const Duration(milliseconds: 200));
      final fin = painter(tester).locals.single.componentById(_compId)! as LinearGradientComponent;
      expect(fin.start, docComponent().start, reason: '松手后画的就是文档里的');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });
  }
}
