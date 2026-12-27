// The hint on the picture while the brush size or hardness changes: what triggers it, what it says
// and where it is drawn. Also the message for a click without a history source.
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';
import 'package:lightkiln/widgets/preview/brush_cursor.dart';
import 'package:lightkiln/widgets/preview/brush_hud.dart';
import 'package:lightkiln/widgets/preview/hi_res_tile_grid_layer.dart';
import 'package:lightkiln/widgets/preview/mask_hint_layer.dart';
import 'package:lightkiln/widgets/preview/viewport_base_layer.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';
import '../helpers/translations.dart';

const _smaller = LogicalKeyboardKey.bracketLeft, _larger = LogicalKeyboardKey.bracketRight;
const _shift = LogicalKeyboardKey.shiftLeft, _alt = LogicalKeyboardKey.altLeft;
const _local = NodeId('l_a');
const _noSource = '请先在「历史记录」中设置画笔源';
const _gone = Duration(milliseconds: 1600);

/// Only desktops have the drag with the right button, and the default platform in tests is Android.
const _desktop = TargetPlatformVariant({TargetPlatform.windows});

class _Viewport extends FakeViewport {
  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

LocalAdjustment _brushLocal() => LocalAdjustment(
  id: _local,
  components: const [BrushComponent(id: NodeId('c_a'))],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

void main() {
  setUp(() => loadTranslations('zh-CN'));

  Future<DevelopHarness> open(WidgetTester tester, DevelopTool tool, {Size size = const Size(1400, 900)}) async {
    final h = await DevelopHarness.pump(tester, viewport: _Viewport.new, size: size);
    final local = tool == DevelopTool.local;
    h.c.read(documentProvider.notifier).applyLoaded(
      EditDocument(source: h.source, locals: [if (local) _brushLocal()]),
    );
    h.c.read(selectedLocalIdProvider.notifier).set(local ? _local : null);
    h.c.read(developToolProvider.notifier).set(tool);
    await h.settle();
    return h;
  }

  Future<void> key(DevelopHarness h, LogicalKeyboardKey k, {bool shift = false}) async {
    if (shift) await h.tester.sendKeyDownEvent(_shift);
    expect(await h.tester.sendKeyEvent(k), isTrue);
    if (shift) await h.tester.sendKeyUpEvent(_shift);
    await h.tester.pump();
  }

  /// Drags the slider called [label] in the panel. [kind] is a finger or the mouse.
  Future<void> slide(DevelopHarness h, String label, {PointerDeviceKind kind = PointerDeviceKind.touch}) async {
    final slider = find.descendant(
      of: find.byWidgetPredicate((w) => w is MiniSlider && w.label == label || w is DevelopSliderTile && w.label == label),
      matching: find.byType(Slider),
    );
    await h.tester.ensureVisible(slider);
    await h.tester.pump();
    final g = await h.tester.startGesture(h.tester.getCenter(slider), kind: kind);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(12, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    if (kind == PointerDeviceKind.mouse) await g.removePointer();
    await h.tester.pump();
  }

  final hudFinder = find.byType(BrushHud);

  /// The text in the hint, or null if there is none or it is transparent.
  String? text(DevelopHarness h) {
    final fade = find.descendant(of: hudFinder, matching: find.byType(FadeTransition)).evaluate();
    if (fade.isEmpty || (fade.single.widget as FadeTransition).opacity.value == 0) return null;
    return h.tester.widget<Text>(find.descendant(of: hudFinder, matching: find.byType(Text))).data;
  }

  Rect label(DevelopHarness h) => h.tester.getRect(
    find.descendant(of: hudFinder, matching: find.byType(DecoratedBox)).first,
  );

  /// The bounding box of a ring on screen.
  Rect onScreen(DevelopHarness h, Finder overlay, BrushTip tip) {
    final box = h.tester.renderObject<RenderBox>(overlay);
    return Rect.fromPoints(box.localToGlobal(tip.bounds.topLeft), box.localToGlobal(tip.bounds.bottomRight));
  }

  Finder overlayOf() => find.byWidgetPredicate((w) => w is LocalMaskOverlay || w is RetouchOverlay);

  /// The rings on the picture: those of the overlay cursor (crosses do not count) and those drawn
  /// by the hint.
  List<Rect> rings(DevelopHarness h) {
    final out = <Rect>[];
    for (final e in find.byType(CustomPaint).evaluate()) {
      final tip = switch ((e.widget as CustomPaint).painter) {
        LocalMaskOverlayPainter(:final cursor, :final tip, cursorStyle: LocalCursorStyle.brushRing) =>
          cursor == null ? null : tip,
        RetouchOverlayPainter(:final cursor, :final tip, sampling: false) => cursor == null ? null : tip,
        BrushHudRingPainter(:final tip) when text(h) != null => tip,
        _ => null,
      };
      if (tip != null) out.add(onScreen(h, overlayOf(), tip));
    }
    return out;
  }

  Future<TestGesture> mouseAt(DevelopHarness h, Offset p, {int buttons = kPrimaryButton}) async {
    final g = await h.tester.createGesture(kind: PointerDeviceKind.mouse, buttons: buttons);
    await g.addPointer(location: Offset.zero);
    await g.moveTo(p);
    await h.tester.pump();
    return g;
  }

  /// Paints a stroke with a mouse or a finger.
  Future<void> paint(DevelopHarness h, TestGesture g, Offset from) async {
    await g.down(from);
    for (var i = 0; i < 5; i++) {
      await g.moveBy(const Offset(12, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await h.tester.pump();
  }

  testWidgets('local brush: keys and sliders show the hint with the same number as the panel; gone after a bit more than a second', (tester) async {
    final h = await open(tester, DevelopTool.local);
    expect(text(h), isNull);
    await key(h, _larger);
    expect(text(h), '大小 1.8');
    expect(find.text('1.8'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 900));
    expect(text(h), '大小 1.8');
    await key(h, _smaller);
    expect(text(h), '大小 1.5');
    await tester.pump(const Duration(milliseconds: 900));
    expect(text(h), '大小 1.5', reason: 'counts from the last change');
    await key(h, _larger, shift: true);
    expect(text(h), '硬度 80');
    await tester.pump(_gone);
    await tester.pump(_gone);
    expect(text(h), isNull);
    await slide(h, '大小');
    expect(text(h), '大小 ${formatBrushSize(h.c.read(brushSettingsProvider).radius)}');
    await slide(h, '硬度');
    expect(text(h), '硬度 ${(h.c.read(brushSettingsProvider).hardness * 100).round()}');
    await tester.pump(_gone);
    await tester.pump(_gone);
    expect(text(h), isNull);
    await h.finish();
  });

  testWidgets('retouch tools: same notation as the panel; the drag with the right button shows the hint too, next to the fixed ring', (tester) async {
    final h = await open(tester, DevelopTool.spotHeal);
    h.c.read(retouchToolProvider.notifier).setBrush(RetouchToolKind.spotHeal, const RetouchBrush());
    await tester.pump();
    await key(h, _larger);
    expect(text(h), '大小 2.4');
    await key(h, _smaller, shift: true);
    expect(text(h), '硬度 90%');
    String size() => '大小 ${formatBrushSize(h.c.read(retouchToolProvider).brushOf(RetouchToolKind.spotHeal).radius)}';
    await slide(h, '大小');
    expect(text(h), size());
    expect(text(h), isNot('大小 2.4'));
    await tester.pump(_gone);
    await tester.pump(_gone);
    final p = h.rect.center;
    final g = await mouseAt(h, p, buttons: kSecondaryMouseButton);
    await tester.sendKeyDownEvent(_alt);
    await g.down(p);
    await g.moveBy(const Offset(6, 0));
    await tester.pump();
    expect(text(h), isNull, reason: 'not changed yet');
    await g.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(text(h), size());
    expect(rings(h), hasLength(1));
    expect(rings(h).single.center, offsetMoreOrLessEquals(p, epsilon: 0.01));
    expect(label(h).center.dx, closeTo(p.dx, 0.6));
    expect(label(h).top, greaterThanOrEqualTo(rings(h).single.bottom));
    expect(label(h).top, lessThan(rings(h).single.bottom + 16));
    await g.up();
    await tester.sendKeyUpEvent(_alt);
    await tester.pump();
    await g.removePointer();
    await h.finish();
  }, variant: _desktop);

  testWidgets('goes away at once on a pointer down, a change of the tool or a change of the photo; changing only the tool or the photo, or writing the setting directly, does not show it', (tester) async {
    final h = await open(tester, DevelopTool.local);
    final g = await mouseAt(h, h.rect.center);
    await key(h, _larger);
    expect(text(h), isNotNull);
    await g.down(h.rect.center);
    await tester.pump();
    expect(text(h), isNull, reason: 'pointer down');
    await g.up();
    await g.removePointer();
    await h.finish();
    await key(h, _larger);
    h.c.read(developToolProvider.notifier).set(DevelopTool.dodgeBurn);
    await tester.pump();
    expect(text(h), isNull, reason: 'tool changed');
    await h.settle();
    expect(text(h), isNull);
    h.c.read(brushSettingsProvider.notifier).setRadius(0.1);
    h.c.read(brushSettingsProvider.notifier).setHardness(0.1);
    await tester.pump();
    expect(text(h), isNull, reason: 'setting written directly');
    await key(h, _larger);
    expect(text(h), isNotNull);
    h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
    await tester.pump();
    expect(text(h), isNull, reason: 'photo change');
    await h.finish();
    expect(text(h), isNull);
  });

  group('only ever one ring on the picture', () {
    testWidgets('pointer over the photo, or the mouse not moved after a stroke: the ring is at the mouse, and the hint only adds the number', (tester) async {
      final h = await open(tester, DevelopTool.local);
      final p = h.rect.center + const Offset(80, 40);
      final g = await mouseAt(h, p);
      await key(h, _larger);
      expect(rings(h).single.center, offsetMoreOrLessEquals(p, epsilon: 0.01));
      await paint(h, g, p);
      final end = p + const Offset(60, 0);
      expect(rings(h).single.center, offsetMoreOrLessEquals(end, epsilon: 0.01), reason: 'the ring is still there after painting');
      await key(h, _larger);
      expect(rings(h).single.center, offsetMoreOrLessEquals(end, epsilon: 0.01));
      expect(label(h).center.dx, closeTo(end.dx, 0.6));
      // The hint follows the ring.
      await g.moveTo(end + const Offset(50, 30));
      await tester.pump();
      expect(rings(h), hasLength(1));
      expect(label(h).center.dx, closeTo(end.dx + 50, 0.6));
      // The ring is gone and the hint stays where it was.
      final at = label(h);
      await g.removePointer();
      await tester.pump();
      expect(text(h), isNotNull);
      expect(label(h), at);
      expect(rings(h), isEmpty);
      await h.finish();
    });

    for (final tool in [DevelopTool.local, DevelopTool.spotHeal]) {
      testWidgets('${tool.name}: a mouse stroke that ends outside the photo leaves no ring there, and the ring of the hint is in the center of the preview area', (tester) async {
        final h = await open(tester, tool, size: const Size(1100, 1000));
        final photo = tester.getRect(overlayOf());
        expect(photo.top, greaterThan(h.rect.top + 60), reason: 'this window has black bars above and below the photo');
        final from = photo.topCenter + const Offset(0, 40);
        final g = await mouseAt(h, from);
        // Painted out and back, and released inside the photo: the ring stays.
        await g.down(from);
        for (final d in const [Offset(10, 0), Offset(10, -60), Offset(20, 40)]) {
          await g.moveTo(from + d);
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await tester.pump();
        expect(h.c.read(activeBrushProvider).current!.cursor, isNotNull);
        // Released on the black bar.
        await g.moveTo(from);
        await g.down(from);
        for (final d in const [Offset(10, 0), Offset(10, -60)]) {
          await g.moveTo(from + d);
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up();
        await tester.pump();
        expect(h.c.read(activeBrushProvider).current!.cursor, isNull);
        await key(h, _larger);
        expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center, epsilon: 0.01));
        await g.removePointer();
        await h.finish();
      });

      testWidgets('${tool.name}: zoomed in and released outside the preview area, where the photo still extends: no ring stays there either', (tester) async {
        final h = await open(tester, tool);
        final v = h.rect.size;
        tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!.value =
            Matrix4.identity()
              ..translateByDouble(-v.width, -v.height, 0, 1)
              ..scaleByDouble(3, 3, 1, 1);
        await tester.pump();
        final from = h.rect.centerRight - const Offset(40, 0);
        final g = await mouseAt(h, from);
        await g.down(from);
        for (final dx in const [10.0, 30.0, 70.0, 90.0]) {
          await g.moveTo(from + Offset(dx, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(tester.getRect(overlayOf()).contains(from + const Offset(90, 0)), isTrue);
        await g.up();
        await tester.pump();
        expect(h.c.read(activeBrushProvider).current!.cursor, isNull);
        await key(h, _larger);
        expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center, epsilon: 0.01));
        await g.removePointer();
        await h.finish();
      });
    }

    testWidgets('dragging a slider after a stroke with a finger in spot heal: the ring is in the center of the preview area', (tester) async {
      final h = await open(tester, DevelopTool.spotHeal);
      final g = await tester.createGesture();
      await paint(h, g, h.rect.center - const Offset(90, 40));
      expect(rings(h), isEmpty);
      await slide(h, '大小');
      expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center, epsilon: 0.01));
      await h.finish();
    });

    testWidgets('dragging a slider after a stroke with a finger in clone: the ring is still the one at the last point', (tester) async {
      final h = await open(tester, DevelopTool.spotRemove);
      h.c.read(retouchToolProvider.notifier).setSource(const Vec2(3000, 2000));
      final g = await tester.createGesture();
      await paint(h, g, h.rect.center);
      expect(rings(h), hasLength(1));
      final at = rings(h).single.center;
      await slide(h, '大小');
      expect(text(h), isNotNull);
      expect(rings(h), hasLength(1));
      expect(rings(h).single.center, offsetMoreOrLessEquals(at, epsilon: 0.01));
      expect(label(h).center.dx, closeTo(at.dx, 0.6));
      await h.finish();
    });

    testWidgets('dragging a slider with a finger after a pen hovered and left: the ring is in the center of the preview area', (tester) async {
      final h = await open(tester, DevelopTool.local);
      final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
      await pen.addPointer(location: h.rect.center + const Offset(100, 100));
      await pen.moveTo(h.rect.center + const Offset(90, 90));
      await tester.pump(const Duration(milliseconds: 400));
      expect(rings(h), isEmpty);
      await slide(h, '大小');
      expect(rings(h), hasLength(1));
      expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center, epsilon: 0.01));
      // The mouse enters while the hint is still there: the ring is the one at the mouse, and the
      // number moves there.
      final g = await mouseAt(h, h.rect.center - const Offset(120, 60));
      expect(text(h), isNotNull);
      expect(rings(h), hasLength(1));
      expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center - const Offset(120, 60), epsilon: 0.01));
      await g.removePointer();
      await h.finish();
    });

    testWidgets('clone without a sample: the ring is at the cross', (tester) async {
      final h = await open(tester, DevelopTool.spotRemove);
      final p = h.rect.center - const Offset(70, 20);
      final g = await mouseAt(h, p);
      expect(rings(h), isEmpty, reason: 'cross');
      await key(h, _larger);
      expect(rings(h), hasLength(1));
      expect(rings(h).single.center, offsetMoreOrLessEquals(p, epsilon: 0.01));
      expect(text(h), '大小 2.4');
      h.c.read(retouchToolProvider.notifier).setSource(const Vec2(3000, 2000));
      await key(h, _larger);
      expect(rings(h), hasLength(1), reason: "the overlay's own ring after a sample is taken");
      await g.removePointer();
      await h.finish();
    });
  });

  testWidgets('pointer not over the photo: the ring is in the center of the preview area, also after zooming in and panning; when a black bar is in the center, it is at the edge of the photo', (tester) async {
    final h = await open(tester, DevelopTool.local, size: const Size(1100, 1000));
    await key(h, _larger);
    expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center, epsilon: 0.01));
    final v = h.rect.size;
    final tc = tester.widget<InteractiveViewer>(find.byType(InteractiveViewer)).transformationController!;
    Matrix4 at(double x, double y) => Matrix4.identity()
      ..translateByDouble(x, y, 0, 1)
      ..scaleByDouble(3, 3, 1, 1);
    tc.value = at(-v.width * 0.7, -v.height * 1.2);
    await tester.pump();
    expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center, epsilon: 0.01), reason: 'the picture has moved, and the ring is still in the center');
    await key(h, _larger);
    expect(rings(h).single.center, offsetMoreOrLessEquals(h.rect.center, epsilon: 0.01));
    // Dragged to the top: the black bar above the photo is in the center.
    tc.value = at(-v.width, 0);
    await tester.pump();
    final photo = tester.getRect(overlayOf());
    expect(photo.top, greaterThan(h.rect.center.dy), reason: 'this window has black bars above and below the photo');
    await key(h, _larger);
    expect(rings(h).single.center, offsetMoreOrLessEquals(Offset(h.rect.center.dx, photo.top), epsilon: 0.01));
    await h.finish();
  });

  testWidgets('pointer in each corner: the number is completely inside the preview area; a stroke that starts on the hint paints as usual', (tester) async {
    final h = await open(tester, DevelopTool.dodgeBurn);
    h.c.read(brushSettingsProvider.notifier).setRadius(0.08);
    await tester.pump();
    final photo = tester.getRect(overlayOf()).deflate(2);
    final g = await mouseAt(h, h.rect.center);
    for (final p in [photo.topLeft, photo.topRight, photo.bottomLeft, photo.bottomRight]) {
      await g.moveTo(p);
      await key(h, _larger);
      await key(h, _smaller);
      expect(text(h), isNotNull);
      expect(h.rect.contains(label(h).topLeft) && h.rect.contains(label(h).bottomRight - const Offset(1, 1)), isTrue);
    }
    await g.moveTo(h.rect.center);
    await key(h, _larger);
    final n = h.c.read(documentProvider).history.length;
    await paint(h, g, label(h).center);
    expect(h.c.read(documentProvider).history.length, n + 1);
    await g.removePointer();
    await h.finish();
  });

  testWidgets('frames without a change of the value neither rebuild nor repaint the layers below the hint', (tester) async {
    final h = await open(tester, DevelopTool.local);
    // Let the timers that were scheduled at the start run out first.
    await h.finish();
    for (final hover in [false, true]) {
      final g = hover ? await mouseAt(h, h.rect.center) : null;
      final layers = <RenderObject>{}, widgets = <Element>{};
      for (final t in [HiResTileGridLayer, ViewportBaseLayer, MaskHintLayer]) {
        final e = find.byType(t).evaluate().single;
        widgets.add(e);
        layers.add(e.renderObject!);
      }
      final painted = <RenderObject>[], built = <Element>[], all = <RenderObject>[];
      addTearDown(() {
        debugOnProfilePaint = null;
        debugOnRebuildDirtyWidget = null;
      });
      debugOnProfilePaint = (r) {
        all.add(r);
        if (layers.contains(r)) painted.add(r);
      };
      debugOnRebuildDirtyWidget = (e, _) {
        if (widgets.contains(e)) built.add(e);
      };
      await key(h, _larger);
      expect(painted, isNotEmpty, reason: 'in the frame that changes the value, the cursor is in the same layer as they are and is counted');
      painted.clear();
      built.clear();
      all.clear();
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      debugOnProfilePaint = null;
      debugOnRebuildDirtyWidget = null;
      expect(text(h), isNull, reason: 'faded out');
      expect(all, isNotEmpty, reason: 'the hint repainted itself while fading out');
      expect(painted, isEmpty);
      expect(built, isEmpty);
      await g?.removePointer();
    }
    await h.finish();
  });

  group('no history source', () {
    for (final tool in [DevelopTool.historyBrush, DevelopTool.historyRestore]) {
      testWidgets('${tool.name}: a click or a drag shows a message and does not paint; no message when it becomes a pinch zoom, nor with a source', (tester) async {
        final h = await open(tester, tool);
        final before = h.c.read(documentProvider);
        final p = h.rect.center + const Offset(60, 30);
        void says(bool yes) => expect(text(h), yes ? _noSource : null);

        // A tap: the message comes only on release.
        final tap = await tester.startGesture(p);
        await tester.pump(const Duration(milliseconds: 30));
        says(false);
        await tap.up();
        await tester.pump();
        says(true);
        expect(label(h).center.dx, closeTo(p.dx, 0.6));
        expect((label(h).center.dy - p.dy).abs(), lessThan(60), reason: 'at the pointer down position');
        await tester.pump(const Duration(milliseconds: 1700));
        says(true);
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump(const Duration(milliseconds: 300));
        says(false);

        // The message comes once the drag passes the threshold, at the pointer down position.
        final drag = await tester.startGesture(p);
        for (var i = 0; i < 5; i++) {
          await drag.moveBy(const Offset(12, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        says(true);
        expect(label(h).center.dx, closeTo(p.dx, 0.6));
        await drag.up();
        await h.finish();
        says(false);

        // Pinch zoom.
        final one = await tester.startGesture(p, pointer: 21);
        await tester.pump(const Duration(milliseconds: 16));
        final two = await tester.startGesture(p + const Offset(80, 0), pointer: 22);
        for (var i = 0; i < 5; i++) {
          await one.moveBy(const Offset(-15, 0));
          await two.moveBy(const Offset(15, 0));
          await tester.pump(const Duration(milliseconds: 16));
          says(false);
        }
        await one.up();
        await two.up();
        await tester.pump();
        says(false);
        expect(h.zoom, greaterThan(1));

        final now = h.c.read(documentProvider);
        expect(now.doc, before.doc);
        expect((now.history.length, now.index), (before.history.length, before.index));
        expect(FakeViewport.of(h.c).strokes, isEmpty);

        // With a source.
        h.c.read(documentProvider.notifier).apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 0.3)));
        await h.settle();
        h.c.read(historyPanelProvider.notifier).selectBrushSource(0);
        await h.settle();
        expect(h.c.read(historyPanelProvider).brushSource, isNotNull);
        final g = await tester.createGesture();
        await paint(h, g, p);
        says(false);
        expect(FakeViewport.of(h.c).strokes, hasLength(1));
        await h.finish();
      });
    }
  });
}
