// Layout of the develop screen. Narrow windows use the vertical one. The small histogram in
// portrait always stays completely inside the preview area. Opening the curve hides the histogram,
// and leaving it restores the previous state.
import 'dart:io';

import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/app/format_label.dart';
import 'package:lightkiln/widgets/develop/histogram_panel.dart';
import 'package:lightkiln/widgets/develop/horizontal_adjustment_panel.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_micro_bar.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_section.dart';
import 'package:lightkiln/widgets/develop/vertical_adjustment_panel.dart';
import 'package:lightkiln/widgets/tether/tether_widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../helpers/develop_harness.dart';
import '../helpers/roboto.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  for (final (size, vertical) in [
    (const Size(400, 390), true),
    (const Size(484, 400), true),
    (const Size(590, 800), true),
    (const Size(600, 400), false),
    (const Size(673, 841), true),
    (const Size(719, 800), true),
    (const Size(720, 800), false),
    (const Size(841, 673), false),
  ]) {
    testWidgets('$size: ${vertical ? 'vertical' : 'horizontal'} layout, nothing outside the window, and room for the photo', (tester) async {
      final h = await DevelopHarness.pump(tester, size: size);
      final panel = find.byType(vertical ? VerticalAdjustmentPanel : HorizontalAdjustmentPanel);
      expect(panel, findsOneWidget);
      expect(tester.getRect(panel).right, lessThanOrEqualTo(size.width));
      expect(tester.getRect(panel).bottom, lessThanOrEqualTo(size.height));
      expect(h.rect.height, greaterThan(40));
      expect(h.rect.width, greaterThan(100));
      await h.settle();
    });
  }

  for (final (size, bars, height) in [
    (const Size(406, 902), (44.0, 17.0), 451.0),
    (const Size(393, 852), (59.0, 34.0), 426.0),
    (const Size(360, 780), (28.0, 16.0), 400.0),
    (const Size(360, 640), (24.0, 0.0), 384.0),
  ]) {
    testWidgets('$size: the panel is $height high until it is dragged; on a tall phone a landscape photo keeps the full width', (tester) async {
      final scale = tester.view.devicePixelRatio;
      tester.view.padding = FakeViewPadding(top: bars.$1 * scale, bottom: bars.$2 * scale);
      addTearDown(tester.view.resetPadding);
      final h = await DevelopHarness.pump(tester, size: size);
      final panel = find.ancestor(of: find.byType(VerticalAdjustmentPanel), matching: find.byType(AnimatedContainer)).first;
      expect(tester.getSize(panel).height, height);
      if (size.height > 780) expect(h.rect.height, greaterThanOrEqualTo(h.rect.width * 2 / 3));

      await tester.dragFrom(tester.getTopLeft(panel) + const Offset(150, 5), const Offset(0, 60));
      await h.settle();
      expect(tester.getSize(panel).height, lessThan(height - 30));
    });
  }

  group('low window', () {
    final panel = find.ancestor(of: find.byType(VerticalAdjustmentPanel), matching: find.byType(AnimatedContainer)).first;
    final strip = find.byType(TetherThumbStrip);

    Future<void> resize(WidgetTester tester, DevelopHarness h, Size size) async {
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      await h.settle();
    }

    testWidgets('the panel follows the handle and keeps the info bar and the tabs at its lowest; the filmstrip comes back when the window gets higher', (tester) async {
      final h = await DevelopHarness.pump(tester, size: const Size(420, 400));
      Future<double> drag(double dy) async {
        final before = tester.getSize(panel).height;
        final gesture = await tester.startGesture(
          tester.getTopLeft(panel) + const Offset(210, 5),
          kind: PointerDeviceKind.mouse,
        );
        // Two events in one frame.
        for (var i = 0; i < 10; i++) {
          await gesture.moveBy(Offset(0, dy / 10));
          if (i.isOdd) await tester.pump(const Duration(milliseconds: 16));
        }
        await gesture.up();
        await h.settle();
        return before - tester.getSize(panel).height;
      }

      final photo = h.rect.height;
      expect(await drag(50), closeTo(50, 5));
      expect(h.rect.height, closeTo(photo + 50, 5));
      expect(await drag(-30), closeTo(-30, 5));
      await drag(300);
      expect(tester.getSize(panel).height, 160);

      await resize(tester, h, const Size(420, 800));
      expect(strip, findsOneWidget);
      await h.finish();
    });

    testWidgets('no room for the filmstrip: a tap on the handle does not count, and it is still there when the window gets higher', (tester) async {
      final h = await DevelopHarness.pump(tester, size: const Size(420, 400));
      Future<void> tap() async {
        await tester.tapAt(tester.getTopLeft(panel) + const Offset(210, 5));
        await h.settle();
      }

      expect(strip, findsNothing);
      await tap();
      await resize(tester, h, const Size(420, 800));
      expect(strip, findsOneWidget);
      await tap();
      expect(strip, findsNothing);
      await h.finish();
    });
  });

  // The tab row of the tools grows with the system font size, and the lowest panel must have room
  // for it.
  for (final (size, textScale) in [
    (const Size(412, 915), 1.3),
    (const Size(412, 915), 2.0),
    (const Size(420, 400), 2.0),
  ]) {
    testWidgets('$size, font scale $textScale: with the panel at its lowest, the tabs of the tools are completely inside it', (tester) async {
      if (!await loadRoboto(tester)) return;
      final h = await DevelopHarness.pump(tester, size: size, textScale: textScale);
      final panel = find.ancestor(of: find.byType(VerticalAdjustmentPanel), matching: find.byType(AnimatedContainer));
      await tester.dragFrom(tester.getTopLeft(panel.first) + const Offset(210, 5), const Offset(0, 500));
      await h.settle();
      expect(tester.getRect(find.byType(TabBar)).bottom, lessThanOrEqualTo(tester.getRect(panel.first).bottom));
      await h.finish();
    });
  }

  testWidgets('filter switched off, or landscape and portrait swapped: the filmstrip stays at the current photo', (tester) async {
    final h = await DevelopHarness.pump(tester);
    final paths = [for (var i = 0; i < 60; i++) p.join(p.dirname(h.a), '$i.jpg')];
    final shots = h.c.read(shotsNotifierProvider.notifier);
    await tester.runAsync(() async {
      for (final path in paths) {
        File(path).writeAsBytesSync([0, 1, 2, 3]);
      }
      await shots.addFiles(paths);
    });
    h.c.read(selectShotProvider)(shots.shotByPath(paths[30])!);
    shots.updateRating(paths[30], 5);
    await h.settle();
    final current = find.byWidgetPredicate((w) => w is FormatLabel && w.path == paths[30]);
    expect(current, findsOneWidget);
    h.c.read(shotFilterProvider.notifier).setMinRating(5);
    await h.settle();
    expect(find.byType(FormatLabel), findsOneWidget);
    h.c.read(shotFilterProvider.notifier).reset();
    await h.settle();
    expect(current, findsOneWidget);
    for (final size in const [Size(420, 700), Size(1400, 900)]) {
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      await h.settle();
      expect(current, findsOneWidget, reason: '$size');
    }
  });

  // English texts are longer than Chinese ones. In the vertical layout the curve is an overlay on
  // the preview area, and the button is in the bar at the bottom.
  for (final (size, textScale) in [
    (const Size(1280, 800), 1.0),
    (const Size(800, 1280), 1.0),
    (const Size(360, 780), 1.3),
  ]) {
    testWidgets('$size, font scale $textScale: the Reset button of the curve is completely inside the panel in English', (tester) async {
      if (!await loadRoboto(tester)) return;
      loadTranslations('en-US');
      final h = await DevelopHarness.pump(tester, size: size, textScale: textScale);
      final vertical = find.byType(VerticalAdjustmentPanel).evaluate().isNotEmpty;
      if (vertical) {
        h.c.read(activeOverlayProvider.notifier).open(const CurveActiveOverlay());
      } else {
        h.c.read(developToolProvider.notifier).set(DevelopTool.curve);
      }
      await h.settle();
      final panel = tester.getRect(find.byType(vertical ? CurveMicroBar : CurveSection));
      final reset = tester.getRect(find.widgetWithText(TextButton, 'Reset'));
      expect(reset.left, greaterThan(panel.left));
      expect(reset.right, lessThanOrEqualTo(panel.right));
    });
  }

  testWidgets('portrait: the small histogram stays inside the preview area when the panel is raised or the window gets lower, and returns to its place afterwards', (tester) async {
    final h = await DevelopHarness.pump(tester, size: const Size(420, 700));
    final histogram = find.byType(LiveHistogramPanel);
    Rect at() => tester.getRect(histogram);
    void expectInside() {
      expect(h.rect.contains(at().topLeft), isTrue, reason: '${at()} is inside ${h.rect}');
      expect(h.rect.right >= at().right && h.rect.bottom >= at().bottom, isTrue, reason: '${at()} is inside ${h.rect}');
    }

    await tester.drag(histogram, const Offset(1000, 1000));
    await h.settle();
    expectInside();
    final corner = at();
    expect(corner.right, closeTo(h.rect.right, 1));
    expect(corner.bottom, closeTo(h.rect.bottom, 1));

    tester.view.physicalSize = const Size(420, 560) * tester.view.devicePixelRatio;
    await h.settle();
    expectInside();
    tester.view.physicalSize = const Size(420, 700) * tester.view.devicePixelRatio;
    await h.settle();
    expect(at(), corner);

    // The window gets lower again and pushes it up. A drag starts from where it is seen, and two
    // events in one frame both count.
    tester.view.physicalSize = const Size(420, 560) * tester.view.devicePixelRatio;
    await h.settle();
    final gesture = await tester.startGesture(at().center, kind: PointerDeviceKind.mouse);
    await gesture.moveBy(const Offset(-10, -10)); // Recognized as a drag.
    await tester.pump();
    final from = at();
    for (var i = 0; i < 4; i++) {
      await gesture.moveBy(const Offset(-10, -5));
      await gesture.moveBy(const Offset(-10, -5));
      await tester.pump();
    }
    await gesture.up();
    await h.settle();
    expect(at(), from.shift(const Offset(-80, -40)));
  });

  for (final collapsed in [false, true]) {
    testWidgets('histogram ${collapsed ? 'collapsed' : 'expanded'} before the curve opens: leaving the curve or going to another page returns to that state', (tester) async {
      final h = await DevelopHarness.pump(tester);
      bool now() => h.c.read(histogramCollapsedProvider);
      h.c.read(histogramCollapsedProvider.notifier).set(collapsed);
      await h.settle();

      await tester.tap(find.byTooltip('曲线'));
      await h.settle();
      expect(find.byType(CurveSection), findsOneWidget);
      expect(now(), isTrue);
      tester.widget<CurveSection>(find.byType(CurveSection)).onDone!();
      await h.settle();
      expect(find.byType(CurveSection), findsNothing);
      expect(now(), collapsed);

      await tester.tap(find.byTooltip('曲线'));
      await h.settle();
      h.c.read(developToolProvider.notifier).set(DevelopTool.color);
      await h.settle();
      expect(now(), collapsed);
    });
  }
}
