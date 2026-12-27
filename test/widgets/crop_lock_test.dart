// Crop: once an aspect ratio is chosen, every drag keeps it. Only the free option allows any shape.
import 'dart:math' as math;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/crop_params.dart';
import 'package:e4pix/core/models/crop_ratio.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/v1_document_interop.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/preview/crop_overlay.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

const _source = SourceInfo(6000, 4000);

/// Where a handle is on the frame: horizontally -1 / 0 / 1 for left / center / right, and
/// vertically the same way.
const _handles = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)];

void main() {
  setUp(() => loadTranslations('zh-CN'));

  CropParams draft(DevelopHarness h) => h.c.read(cropDraftProvider);
  CropAspect aspect(DevelopHarness h) => h.c.read(cropAspectProvider);

  /// Width ÷ height of the crop, without rounding.
  double shape(CropParams c) => c.width / c.height * c.photoAspectFor(_source.width, _source.height);

  /// Opens the develop screen in crop editing. The photo has the crop [crop].
  Future<DevelopHarness> open(WidgetTester tester, {CropParams? crop, Size size = const Size(1400, 900)}) async {
    final h = await DevelopHarness.pump(tester, source: _source, size: size);
    if (crop != null) {
      h.c
          .read(documentProvider.notifier)
          .applyLoaded(
            const EditDocument(source: _source).copyWith(geometry: const DocumentGeometry().withCropParams(crop)),
          );
    }
    await h.settle();
    await tester.tap(find.byTooltip('裁剪'));
    await h.settle();
    return h;
  }

  Future<void> pick(WidgetTester tester, String label) async {
    await tester.ensureVisible(find.text(label));
    await tester.tap(find.text(label));
    await tester.pump();
  }

  /// Drags [handle] of the frame by [by] without releasing. A position near (0, 0) is inside the
  /// frame.
  Future<TestGesture> drag(
    DevelopHarness h,
    (int, int) handle,
    Offset by, {
    PointerDeviceKind kind = PointerDeviceKind.touch,
  }) async {
    final view = h.tester.getRect(find.byType(CropOverlay));
    final c = draft(h);
    // With a frame of the whole photo, the handles are on the edge of the picture, and the lines on
    // the right and at the bottom are already outside.
    final at = Offset(
      math.min((c.x + c.width * (handle.$1 + 1) / 2) * view.width, view.width - 1),
      math.min((c.y + c.height * (handle.$2 + 1) / 2) * view.height, view.height - 1),
    );
    final g = await h.tester.startGesture(view.topLeft + at, kind: kind);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(by / 4);
      await h.tester.pump();
    }
    return g;
  }

  /// The point that does not move: the opposite corner, or the middle of the opposite side when a
  /// side is dragged.
  void expectAnchored(CropParams now, CropParams before, (int, int) handle, String why) {
    double at(int side, double from, double length) => from + length * (1 - side) / 2;
    expect(at(handle.$1, now.x, now.width), closeTo(at(handle.$1, before.x, before.width), 1e-9), reason: why);
    expect(at(handle.$2, now.y, now.height), closeTo(at(handle.$2, before.y, before.height), 1e-9), reason: why);
  }

  for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
    testWidgets('${kind.name}: dragging any of the eight handles keeps the ratio, and the opposite side does not move', (tester) async {
      final h = await open(tester);
      await pick(tester, '16:9');
      expect(shape(draft(h)), closeTo(16 / 9, 1e-9));
      final small = draft(h).copyWith(x: 0.3, y: 0.3, width: 0.4, height: 0.4 * 1.5 / (16 / 9));
      for (final (sx, sy) in _handles) {
        for (final by in const [Offset(50, 20), Offset(-30, -45), Offset(-25, 60)]) {
          h.c.read(cropDraftProvider.notifier).reset(small);
          await tester.pump();
          final g = await drag(h, (sx, sy), by, kind: kind);
          final now = draft(h);
          final why = '($sx, $sy) $by';
          expect(shape(now), closeTo(16 / 9, 1e-9), reason: why);
          expectAnchored(now, small, (sx, sy), why);
          // When a side is dragged, that side of the frame follows the finger.
          final view = tester.getRect(find.byType(CropOverlay));
          if (sy == 0) expect((now.width - small.width) * view.width, closeTo(sx * by.dx, 1e-6), reason: why);
          if (sx == 0) expect((now.height - small.height) * view.height, closeTo(sy * by.dy, 1e-6), reason: why);
          expect(aspect(h), const CropAspect(CropRatio.r16x9));
          await g.up();
          await h.settle();
        }
      }
      await h.finish();
    });
  }

  testWidgets('stops at the edge of the photo and at the smallest size without distortion', (tester) async {
    final h = await open(tester);
    await pick(tester, '1:1');
    final small = draft(h).copyWith(x: 0.35, y: 0.3, width: 0.2, height: 0.3);
    for (final (sx, sy) in _handles) {
      for (final out in [true, false]) {
        h.c.read(cropDraftProvider.notifier).reset(small);
        await tester.pump();
        final g = await drag(h, (sx, sy), Offset(sx * 3000, sy * 3000) * (out ? 1 : -1));
        final now = draft(h);
        final why = '($sx, $sy) ${out ? 'outward' : 'inward'}';
        expect(shape(now), closeTo(1, 1e-9), reason: why);
        expectAnchored(now, small, (sx, sy), why);
        if (out) {
          final gaps = [now.x, now.y, 1 - now.x - now.width, 1 - now.y - now.height];
          expect(gaps.reduce(math.min), closeTo(0, 1e-12), reason: why);
          expect(gaps.reduce(math.min), greaterThanOrEqualTo(-1e-15), reason: why);
        } else {
          expect(math.min(now.width, now.height), closeTo(0.05, 1e-9), reason: why);
        }
        await g.up();
        await h.settle();
      }
    }
    await h.finish();
  });

  testWidgets('the free option does not move the frame; afterwards a drag in one direction changes only that direction', (tester) async {
    final h = await open(tester);
    await pick(tester, '3:2');
    h.c.read(cropDraftProvider.notifier).reset(const CropParams(x: 0.3, y: 0.3, width: 0.4, height: 0.4));
    await tester.pump();
    final before = draft(h);
    var g = await drag(h, (0, 1), const Offset(0, -40));
    await g.up();
    expect(draft(h).width, lessThan(before.width), reason: 'locked');
    h.c.read(cropDraftProvider.notifier).reset(before);
    await pick(tester, '自由');
    expect(draft(h), before);
    g = await drag(h, (0, 1), const Offset(0, -40));
    await g.up();
    expect(draft(h).height, lessThan(before.height));
    expect(draft(h), before.copyWith(height: draft(h).height));
    expect(aspect(h), CropAspect.free);
    await h.finish();
  });

  testWidgets('a photo without a crop is free; a chosen ratio is recognized on the next visit, and a reset returns to free', (tester) async {
    final h = await open(tester);
    expect(aspect(h), CropAspect.free);
    // The selected cell tells the screen reader that it is selected.
    Set<String> selected() => {
      for (final e in find.byWidgetPredicate((w) => w is Semantics && w.properties.selected == true).evaluate())
        for (final t in find.descendant(of: find.byWidget(e.widget), matching: find.byType(Text)).evaluate())
          (t.widget as Text).data!,
    };
    expect(selected(), {'自由'});
    for (final (tap, shown, want) in [
      ('原始', '原始', 1.5),
      ('1:1', '1:1', 1.0),
      ('5:4', '5:4', 1.25),
      // Already selected: another tap swaps landscape and portrait.
      ('5:4', '4:5', 0.8),
      ('16:9', '16:9', 16 / 9),
    ]) {
      await pick(tester, tap);
      expect(shape(draft(h)), closeTo(want, 1e-9), reason: shown);
      final g = await drag(h, (1, 1), const Offset(-90, -60));
      expect(selected(), {shown}, reason: 'during the drag');
      await g.up();
      await h.settle();
      final left = draft(h);
      await tester.tap(find.text('应用'));
      await h.settle();
      await tester.tap(find.byTooltip('裁剪'));
      await h.settle();
      expect(draft(h), left);
      expect(selected(), {shown}, reason: 'next visit');
    }
    await tester.tap(find.text('重置'));
    await tester.pump();
    expect(draft(h), CropParams.identity);
    expect(selected(), {'自由'});
    await h.finish();
  });

  testWidgets('one undo after applying returns to the frame and the ratio from before the drag', (tester) async {
    const before = CropParams(x: 0.2, y: 0.1, width: 0.4, height: 0.6, straighten: 2);
    final h = await open(tester, crop: before);
    expect(aspect(h), const CropAspect(CropRatio.r1x1));
    final g = await drag(h, (1, 0), const Offset(-70, 0));
    await g.up();
    final after = draft(h);
    expect(after, isNot(before));
    expect(shape(after), closeTo(1, 1e-9));
    expect(after.straighten, 2);
    await tester.tap(find.text('应用'));
    await h.settle();
    CropParams saved() => h.c.read(documentProvider).doc!.geometry.cropParams;
    expect(saved(), after);
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(saved(), before);
    await h.finish();
  });

  testWidgets('while cropping, Ctrl+Z and Ctrl+Shift+Z leave the document alone, like the grayed out buttons in the top bar; afterwards they work as usual', (tester) async {
    const before = CropParams(x: 0.2, y: 0.1, width: 0.4, height: 0.6);
    final h = await open(tester, crop: before);
    await tester.tap(find.text('取消'));
    await h.settle();
    final document = h.c.read(documentProvider.notifier);
    document.apply((d) => d.copyWith(develop: d.develop.copyWith(exposure: 1)), labelKeys: const ['exposure']);
    document.undo();
    DevelopParams develop() => h.c.read(documentProvider).doc!.develop;
    Future<void> keys(bool shift) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    expect((h.c.read(documentProvider).canUndo, h.c.read(documentProvider).canRedo), (true, true));
    await tester.tap(find.byTooltip('裁剪'));
    await h.settle();
    final state = h.c.read(documentProvider);
    await keys(false);
    await keys(true);
    expect(h.c.read(documentProvider), same(state));
    expect(draft(h), before);

    await tester.tap(find.text('取消'));
    await h.settle();
    await keys(true);
    expect(develop().exposure, 1);
    await keys(false);
    expect(develop().exposure, 0);
    await h.finish();
  });

  testWidgets('applied after swapping landscape and portrait and after rotating: one undo returns to the original', (tester) async {
    const before = CropParams(x: 0.2, y: 0.1, width: 0.6, height: 0.6, straighten: -3);
    final h = await open(tester, crop: before);
    CropParams saved() => h.c.read(documentProvider).doc!.geometry.cropParams;
    for (final change in [
      () => pick(tester, '原始'),
      () async {
        await pick(tester, '5:4');
        await pick(tester, '5:4');
      },
      () => tester.tap(find.byTooltip('顺时针旋转 90°')),
    ]) {
      expect(aspect(h), const CropAspect(CropRatio.original));
      await change();
      await tester.pump();
      expect(shape(draft(h)), lessThan(1));
      await tester.tap(find.text('应用'));
      await h.settle();
      expect(saved(), isNot(before));
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(saved(), before);
      await tester.tap(find.byTooltip('裁剪'));
      await h.settle();
      expect(draft(h), before);
    }
    await h.finish();
  });

  for (final saved in const [
    CropParams(x: 1 / 3, y: 0.123456789, width: 0.4, height: 0.31, orientation: 1, straighten: 1.7),
    CropParams(x: 0.1, y: 0.1, width: 0.5, height: 0.502, orientation: 3, flipV: true),
    CropParams(orientation: 2),
  ]) {
    testWidgets('crop stored earlier (rotated ${saved.orientation * 90}°): opening it and then applying or canceling changes nothing', (tester) async {
      final h = await open(tester, crop: saved);
      final doc = h.c.read(documentProvider).doc!;
      expect(draft(h), saved);
      await tester.tap(find.text('应用'));
      await h.settle();
      expect(identical(h.c.read(documentProvider).doc, doc), isTrue);
      await tester.tap(find.byTooltip('裁剪'));
      await h.settle();
      expect(draft(h), saved);
      await tester.tap(find.byTooltip('顺时针旋转 90°'));
      await tester.pump();
      await tester.tap(find.text('取消'));
      await h.settle();
      expect(identical(h.c.read(documentProvider).doc, doc), isTrue);
      await h.finish();
    });
  }

  for (final (button, clockwise) in [('顺时针旋转 90°', true), ('逆时针旋转 90°', false)]) {
    testWidgets('$button: the frame turns with the picture and keeps its content, the ratio is swapped too, and a lock stays locked', (tester) async {
      const before = CropParams(x: 0.1, y: 0.2, width: 0.45, height: 0.45, straighten: 7, flipH: true);
      final h = await open(tester, crop: before);
      expect(aspect(h), const CropAspect(CropRatio.original));
      await pick(tester, '3:2');
      h.c.read(cropDraftProvider.notifier).reset(before);
      await tester.pump();

      /// The point in the source image at the center of the frame and at the middle of its top
      /// side.
      Vec2 at(CropParams c, double u, double v) {
        final chain = GeometryChain.of(_source, c.geometry);
        final size = chain.sizeOf(GeoSpace.oriented);
        return chain.map(
          Vec2((c.x + c.width * u) * size.width, (c.y + c.height * v) * size.height),
          from: GeoSpace.oriented,
          to: GeoSpace.canonical,
        )!;
      }

      await tester.tap(find.byTooltip(button));
      await tester.pump();
      final now = draft(h);
      expect(now.orientation, clockwise ? 1 : 3);
      expect(shape(now), closeTo(2 / 3, 1e-9));
      expect(find.text('2:3'), findsOneWidget);
      expect(aspect(h), const CropAspect(CropRatio.r3x2, swapped: true));
      expect((at(now, 0.5, 0.5) - at(before, 0.5, 0.5)).length, lessThan(1e-6));
      final right = clockwise ? at(now, 1, 0.5) : at(now, 0, 0.5);
      expect((right - at(before, 0.5, 0)).length, lessThan(1e-6), reason: 'the original top side has turned to the side');

      final g = await drag(h, (0, 1), const Offset(0, -50));
      await g.up();
      expect(shape(draft(h)), closeTo(2 / 3, 1e-9));
      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byTooltip(button));
        await tester.pump();
      }
      expect(draft(h).orientation, 0);
      expect(aspect(h), const CropAspect(CropRatio.r3x2));
      await h.finish();
    });
  }

  testWidgets('narrow phone with the last cell selected: it is visible right from the start', (tester) async {
    final crop = CropParams.identity.withLargestFrame(16 / 9, 1.5);
    final h = await open(tester, crop: crop, size: const Size(360, 780));
    expect(aspect(h), const CropAspect(CropRatio.r16x9));
    final row = tester.getRect(find.ancestor(of: find.text('自由'), matching: find.byType(SingleChildScrollView)).first);
    final chip = tester.getRect(find.text('16:9'));
    expect(chip.left, greaterThanOrEqualTo(row.left));
    expect(chip.right, lessThanOrEqualTo(row.right));
    await h.finish();
  });

  group('recognizing the ratio', () {
    CropAspect of(double shape, {double photo = 1.5, int orientation = 0}) => CropAspect.recognize(
      CropParams(x: 0.1, y: 0.1, width: 0.5, height: 0.5 * photo / shape, orientation: orientation),
      photo,
    );
    test('only within 0.5%', () {
      expect(of(1.25 * 1.004), const CropAspect(CropRatio.r5x4));
      expect(of(1.25 * 0.996), const CropAspect(CropRatio.r5x4));
      expect(of(1.25 * 1.006), CropAspect.free);
      expect(of(1.25 * 0.994), CropAspect.free);
    });
    test('recognized in landscape and portrait; a ratio equal to that of the original photo counts as original', () {
      expect(of(1.5), const CropAspect(CropRatio.original));
      expect(of(2 / 3), const CropAspect(CropRatio.r3x2, swapped: true));
      expect(of(1.5, photo: 2 / 3), const CropAspect(CropRatio.r3x2));
      expect(of(9 / 16), const CropAspect(CropRatio.r16x9, swapped: true));
      expect(of(1 / 1.7, photo: 1.7), const CropAspect(CropRatio.original, swapped: true));
      expect(of(1.4), CropAspect.free);
    });
    test('no crop', () => expect(CropAspect.recognize(CropParams.identity, 1.5), CropAspect.free));
  });
}
