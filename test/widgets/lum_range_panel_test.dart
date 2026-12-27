// The panel of the luminance range. The three zones are three sets of values. The range and the
// feather each have two handles, and dragging one makes a custom curve. Also covers the three zones
// on the dodge page. Uses the real develop screen, the real theme and real gesture recognition.
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/core/theme/app_colors.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_controls.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/tracked_slider.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

const _desktop = TargetPlatformVariant({TargetPlatform.windows});
const _touch = TargetPlatformVariant({TargetPlatform.android});
const _id = NodeId('l_a'), _lum = NodeId('c_lum');

LocalAdjustment _local(LumCurve curve, {String? preset}) => LocalAdjustment(
  id: _id,
  presetId: preset,
  components: [
    const BrushComponent(id: NodeId('c_brush')),
    LuminanceRangeComponent(id: _lum, op: MaskOp.intersect, curve: curve),
  ],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

bool _isHundredth(double v) => (v * 100).round() / 100 == v;

void main() {
  setUp(() => loadTranslations('zh-CN'));

  /// Opens the develop screen on the local adjustments page and selects the item with the luminance
  /// range and that component.
  Future<DevelopHarness> open(
    WidgetTester tester,
    LumCurve curve, {
    Size size = const Size(1400, 900),
    DevelopTool tool = DevelopTool.local,
    String? preset,
    bool select = true,
  }) async {
    final h = await DevelopHarness.pump(tester, size: size);
    h.c.read(documentProvider.notifier).applyLoaded(
      EditDocument(source: h.source, locals: [_local(curve, preset: preset)]),
    );
    h.c.read(developToolProvider.notifier).set(tool);
    if (select) {
      h.c.read(selectedLocalIdProvider.notifier).set(_id);
      if (tool == DevelopTool.local) h.c.read(selectedComponentIdProvider.notifier).set(_lum);
    }
    await h.settle();
    return h;
  }

  DocumentState st(DevelopHarness h) => h.c.read(documentProvider);
  LumCurve curveOf(DevelopHarness h) =>
      (st(h).doc!.localById(_id)!.componentById(_lum)! as LuminanceRangeComponent).curve;
  Future<void> setCurve(DevelopHarness h, LumCurve curve) async {
    h.c.read(documentProvider.notifier).apply(
      (d) => d.updateLocal(
        _id,
        (l) => l.updateComponent(_lum, (x) => (x as LuminanceRangeComponent).copyWith(curve: curve)),
      ),
    );
    await h.settle();
  }

  Finder range() => find.byType(RangeSlider, skipOffstage: false);
  Finder featherRow() =>
      find.byWidgetPredicate((w) => w is MiniSlider && w.label == '羽化', skipOffstage: false);

  /// The text to the right of the range.
  String rangeText(WidgetTester tester) => tester
      .widgetList<Text>(find.descendant(of: find.byType(MiniRangeSlider, skipOffstage: false), matching: find.byType(Text)))
      .last
      .data!;
  int featherShown(WidgetTester tester) => (tester.widget<MiniSlider>(featherRow()).value * 100).round();
  Set<LumPreset> lit(WidgetTester tester) =>
      tester.widget<SegmentedButton<LumPreset>>(find.byType(SegmentedButton<LumPreset>, skipOffstage: false)).selected;

  /// The width of the track.
  double trackWidth(WidgetTester tester) => tester.getRect(range()).width - 32;

  /// The position of the value [v] on the track.
  Offset at(WidgetTester tester, double v) {
    final r = tester.getRect(range());
    return Offset(r.left + 16 + v * (r.width - 32), r.center.dy);
  }

  /// Presses the mouse at [from], drags sideways by [dx] and releases.
  Future<void> drag(DevelopHarness h, Offset from, double dx) async {
    final g = await h.tester.startGesture(from, kind: PointerDeviceKind.mouse);
    await h.tester.pump();
    for (var i = 0; i < 8; i++) {
      await g.moveBy(Offset(dx / 8, 0));
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await g.removePointer();
    await h.settle();
  }

  Future<void> show(DevelopHarness h) async {
    await h.tester.ensureVisible(range());
    await h.settle();
  }

  for (final size in const [Size(1400, 900), Size(420, 900)]) {
    testWidgets('each of the three zones shows its own ends and feather (${size.width.round()} wide)', variant: _desktop, (tester) async {
      final h = await open(tester, const LumPresetCurve(LumPreset.shadows), size: size);
      expect((rangeText(tester), featherShown(tester)), ('0', 75));
      expect(lit(tester), {LumPreset.shadows});
      await setCurve(h, const LumPresetCurve(LumPreset.midtones));
      expect((rangeText(tester), featherShown(tester)), ('50', 50));
      await setCurve(h, const LumPresetCurve(LumPreset.highlights));
      expect((rangeText(tester), featherShown(tester)), ('100', 75));
      await setCurve(h, const LumCustomCurve(lo: 0.33, hi: 0.53, feather: 0.2));
      expect((rangeText(tester), featherShown(tester)), ('33–53', 20));
      expect(lit(tester), isEmpty);
      await setCurve(h, const LumCustomCurve(lo: 0.99, hi: 1, feather: 0));
      expect(rangeText(tester), '99–100');
      // Shrinks when it does not fit, without wrapping.
      final text = find.descendant(of: find.byType(MiniRangeSlider, skipOffstage: false), matching: find.text('99–100'));
      final w = tester.widget<Text>(text);
      expect((w.maxLines, w.softWrap), (1, false));
      final fitted = tester.widget<FittedBox>(find.ancestor(of: text, matching: find.byType(FittedBox)).first);
      expect((fitted.fit, fitted.alignment), (BoxFit.scaleDown, Alignment.centerRight));
      await h.finish();
    });
  }

  testWidgets('dragging the right handle from the midtones: becomes custom, values not dragged stay, one history step, and an undo returns to the midtones', variant: _desktop, (tester) async {
    final h = await open(tester, const LumPresetCurve(LumPreset.midtones));
    await show(h);
    final before = st(h).history.length;
    await drag(h, at(tester, 0.5), 0.2 * trackWidth(tester));
    final c = curveOf(h);
    expect(c, isA<LumCustomCurve>());
    c as LumCustomCurve;
    expect((c.lo, c.feather), (0.5, 0.5));
    expect(c.hi, closeTo(0.7, 0.011));
    expect(_isHundredth(c.hi), isTrue, reason: '${c.hi}');
    expect(st(h).history, hasLength(before + 1));
    expect(lit(tester), isEmpty);
    expect(rangeText(tester), '50–${(c.hi * 100).round()}');
    expect(h.c.read(isUserDraggingSliderProvider), isFalse);
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(curveOf(h), const LumPresetCurve(LumPreset.midtones));
    expect(lit(tester), {LumPreset.midtones});
    await h.finish();
  });

  testWidgets('which handle moves: on top of each other, the drag direction decides; apart, each moves on its own until they meet; close together, the right one can still be caught; a click on the track', variant: _desktop, (tester) async {
    final h = await open(tester, const LumCustomCurve(lo: 0.5, hi: 0.5, feather: 0.1));
    await show(h);
    final w = trackWidth(tester);
    LumCustomCurve c() => curveOf(h) as LumCustomCurve;

    await drag(h, at(tester, 0.5), -0.2 * w);
    expect(c().lo, closeTo(0.3, 0.011));
    expect(c().hi, 0.5);
    await setCurve(h, const LumCustomCurve(lo: 0.5, hi: 0.5, feather: 0.1));
    await drag(h, at(tester, 0.5), 0.2 * w);
    expect(c().lo, 0.5);
    expect(c().hi, closeTo(0.7, 0.011));

    await setCurve(h, const LumCustomCurve(lo: 0.3, hi: 0.7, feather: 0.1));
    await drag(h, at(tester, 0.3), 0.2 * w);
    expect(c().lo, closeTo(0.5, 0.011));
    expect(c().hi, 0.7);
    await drag(h, at(tester, 0.7), -0.4 * w);
    expect(c().hi, c().lo, reason: 'the right one goes no further than the left one');
    expect(c().lo, closeTo(0.5, 0.011));

    // With the handles only some ten pixels apart, dragging the right one to the left moves the
    // right one.
    for (final hi in [0.5, 0.46]) {
      await setCurve(h, LumCustomCurve(lo: 0.4, hi: hi, feather: 0.1));
      expect((hi - 0.4) * w, greaterThan(7));
      await drag(h, at(tester, hi), -0.03 * w);
      expect(c().lo, 0.4, reason: '$hi');
      expect(c().hi, closeTo(hi - 0.03, 0.011), reason: '$hi');
    }

    await setCurve(h, const LumCustomCurve(lo: 0.3, hi: 0.5, feather: 0.1));
    final before = st(h).history.length;
    await tester.tapAt(at(tester, 0.9), kind: PointerDeviceKind.mouse);
    await h.settle();
    expect((c().lo, c().hi), (0.3, 0.9));
    expect(st(h).history, hasLength(before + 1));
    await tester.tapAt(at(tester, 0.05), kind: PointerDeviceKind.mouse);
    await h.settle();
    expect((c().lo, c().hi), (0.05, 0.9));
    expect(st(h).history, hasLength(before + 2));
    expect([c().lo, c().hi, c().feather].every(_isHundredth), isTrue);
    await h.finish();
  });

  testWidgets('after the drag the focus is still on the develop screen and not on a handle; pressing Z zooms as usual', variant: _desktop, (tester) async {
    final h = await open(tester, const LumCustomCurve(lo: 0.3, hi: 0.7, feather: 0.1));
    await show(h);
    final focus = FocusManager.instance.primaryFocus;
    expect(focus?.debugLabel, 'develop keys');
    await drag(h, at(tester, 0.7), -20);
    await tester.tapAt(at(tester, 0.1), kind: PointerDeviceKind.mouse);
    await h.settle();
    expect(FocusManager.instance.primaryFocus, same(focus));
    final thumbs = tester.widgetList<Focus>(find.descendant(of: range(), matching: find.byType(Focus)));
    expect(thumbs.where((f) => f.focusNode != null), hasLength(2));
    expect(thumbs.any((f) => f.focusNode?.hasFocus ?? false), isFalse);
    expect(h.transform, Matrix4.identity());
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
    await tester.pump();
    expect(h.transform, isNot(Matrix4.identity()));
    await h.finish();
  });

  testWidgets('values out of range or in reverse order in the document: the panel shows them all the same, and the document does not change until they are touched', variant: _desktop, (tester) async {
    const wild = LumCustomCurve(lo: -0.2, hi: 1.3, feather: 2);
    final h = await open(tester, wild);
    expect(tester.takeException(), isNull);
    expect((rangeText(tester), featherShown(tester)), ('0–100', 100));
    final doc = st(h).doc;
    const swapped = LumCustomCurve(lo: 0.7, hi: 0.3, feather: 0.1);
    await setCurve(h, swapped);
    expect(tester.takeException(), isNull);
    expect((rangeText(tester), featherShown(tester)), ('70', 10));
    expect(curveOf(h), swapped);
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(st(h).doc, same(doc));
    expect(shownLumRange(wild), (lo: 0.0, hi: 1.0, feather: 1.0));
    expect(shownLumRange(swapped), (lo: 0.7, hi: 0.7, feather: 0.1));
    expect(shownLumRange(const LumCustomCurve(lo: double.nan, hi: 0.4, feather: double.nan)), (lo: 0.0, hi: 0.4, feather: 0.0));
    await h.finish();
  });

  testWidgets('dragging the feather from the highlights also makes it custom and keeps both ends; one history step', variant: _desktop, (tester) async {
    final h = await open(tester, const LumPresetCurve(LumPreset.highlights));
    await tester.ensureVisible(featherRow());
    await h.settle();
    final slider = find.descendant(of: featherRow(), matching: find.byType(Slider));
    final r = tester.getRect(slider);
    final before = st(h).history.length;
    await drag(h, Offset(r.left + 16 + 0.75 * (r.width - 32), r.center.dy), -0.25 * (r.width - 32));
    final c = curveOf(h) as LumCustomCurve;
    expect((c.lo, c.hi), (1.0, 1.0));
    expect(c.feather, closeTo(0.5, 0.011));
    expect(_isHundredth(c.feather), isTrue, reason: '${c.feather}');
    expect(st(h).history, hasLength(before + 1));
    expect(lit(tester), isEmpty);
    expect((rangeText(tester), featherShown(tester)), ('100', (c.feather * 100).round()));
    await h.finish();
  });

  testWidgets('touch: a tap, or press, wait and release, moves nothing; only a sideways drag does, and its direction decides when the handles are on top of each other', variant: _touch, (tester) async {
    final h = await open(tester, const LumCustomCurve(lo: 0.3, hi: 0.5, feather: 0.1));
    await show(h);
    final w = trackWidth(tester);
    final doc = st(h).doc;
    await tester.tapAt(at(tester, 0.9));
    await h.settle();
    var g = await tester.startGesture(at(tester, 0.5));
    await tester.pump(const Duration(milliseconds: 600));
    await g.up();
    await h.settle();
    expect(st(h).doc, same(doc));
    expect(h.c.read(isUserDraggingSliderProvider), isFalse);

    // A sideways drag from far away: the nearer handle comes and follows the finger.
    final before = st(h).history.length;
    g = await tester.startGesture(at(tester, 0.9));
    await g.moveBy(const Offset(-kTouchSlop - 1, 0));
    await tester.pump();
    for (var i = 0; i < 5; i++) {
      await g.moveBy(Offset(-0.02 * w, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(h.c.read(isUserDraggingSliderProvider), isTrue);
    await g.up();
    await h.settle();
    var c = curveOf(h) as LumCustomCurve;
    expect(c.lo, 0.3);
    expect(c.hi, inInclusiveRange(0.9 - 0.1 - (kTouchSlop + 1) / w - 0.011, 0.9 - 0.1 + 0.011));
    expect(st(h).history, hasLength(before + 1));

    await setCurve(h, const LumCustomCurve(lo: 0.5, hi: 0.5, feather: 0.1));
    g = await tester.startGesture(at(tester, 0.5));
    await g.moveBy(const Offset(-kTouchSlop - 1, 0));
    await tester.pump();
    await g.moveBy(Offset(-0.1 * w, 0));
    await tester.pump();
    await g.up();
    await h.settle();
    c = curveOf(h) as LumCustomCurve;
    expect(c.hi, 0.5);
    expect(c.lo, lessThan(0.42));
    await h.finish();
  });

  testWidgets('touch: pressing on the range, waiting and then scrolling up scrolls the panel without changing the values', variant: _touch, (tester) async {
    final h = await open(tester, const LumCustomCurve(lo: 0.3, hi: 0.5, feather: 0.1), size: const Size(1400, 420));
    await show(h);
    final doc = st(h).doc;
    final scroll = tester.state<ScrollableState>(find.ancestor(of: range(), matching: find.byType(Scrollable)).first);
    final from = scroll.position.pixels;
    expect(scroll.position.maxScrollExtent - from, greaterThan(40), reason: 'the panel must have room to scroll further');
    final g = await tester.startGesture(at(tester, 0.5));
    await tester.pump(const Duration(milliseconds: 600));
    for (var i = 0; i < 6; i++) {
      await g.moveBy(const Offset(0, -12));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await h.settle();
    expect(scroll.position.pixels, greaterThan(from + 20));
    expect(st(h).doc, same(doc));
    await h.finish();
  });

  testWidgets('dodge page: none of the three zones is lit while the selected item has a custom range; tapping a zone returns to it; without a selected item, the zone for new items is lit', variant: _desktop, (tester) async {
    const custom = LumCustomCurve(lo: 0.2, hi: 0.6, feather: 0.1);
    final h = await open(tester, custom, tool: DevelopTool.dodgeBurn, preset: BrushToolPreset.dodgeId, select: false);
    expect(lit(tester), {LumPreset.midtones});
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    await h.settle();
    expect(lit(tester), isEmpty);
    expect(find.byType(RangeSlider, skipOffstage: false), findsNothing, reason: 'this page has no slider for the ends');

    final before = st(h).history.length;
    final highlights = find.text('高光', skipOffstage: false);
    await tester.ensureVisible(highlights);
    await tester.tap(highlights);
    await h.settle();
    expect(curveOf(h), const LumPresetCurve(LumPreset.highlights));
    expect(lit(tester), {LumPreset.highlights});
    expect(st(h).history, hasLength(before + 1));
    final doc = st(h).doc;
    await tester.tap(highlights);
    await h.settle();
    expect(st(h).doc, same(doc));
    expect(st(h).history, hasLength(before + 1));
    expect(lit(tester), {LumPreset.highlights});
    await h.finish();
  });

  group('the track shows the feather', () {
    const key = ValueKey('range');

    /// Draws a slider [w] wide to an image and returns, for each pixel on the center line of the
    /// track, how close it is to the fill color (0 = track color, 1 = fill color).
    Future<List<double>> fill(WidgetTester tester, double lo, double hi, double feather, {double w = 332}) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: appTheme(customColorScheme(0xFF888888)),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: RepaintBoundary(
                  key: key,
                  child: SizedBox(
                    width: w,
                    child: TrackedRangeSlider(values: RangeValues(lo, hi), feather: feather, onChanged: (_) {}),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final box = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
      late Uint8List px;
      late int width, height;
      await tester.runAsync(() async {
        final image = await box.toImage();
        width = image.width;
        height = image.height;
        px = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
        image.dispose();
      });
      expect(width, w.round());
      final track = AppColors.outline, full = AppColors.instrumentFill;
      final from = [track.r, track.g, track.b], to = [full.r, full.g, full.b];
      final ch = [0, 1, 2].reduce((a, b) => (to[a] - from[a]).abs() >= (to[b] - from[b]).abs() ? a : b);
      expect((to[ch] - from[ch]).abs(), greaterThan(0.2), reason: 'fill color and track color must be distinguishable');
      final y = height ~/ 2;
      return [for (var x = 0; x < width; x++) (px[(y * width + x) * 4 + ch] / 255 - from[ch]) / (to[ch] - from[ch])];
    }

    // The track goes from 16 to 316, and a handle has a radius of 7.
    testWidgets('both handles on top of each other in the middle, feather 0.5: fades out from the handles and reaches zero exactly at the ends of the track', variant: _desktop, (tester) async {
      final f = await fill(tester, 0.5, 0.5, 0.5);
      for (final side in [-1, 1]) {
        double at(int d) => f[166 + side * d];
        expect(at(12), greaterThan(0.9));
        expect(at(40), lessThan(at(12)));
        expect(at(75), closeTo(0.5, 0.06));
        expect(at(110), lessThan(at(75)));
        expect(at(145), lessThan(0.05));
        for (var d = 12; d < 148; d++) {
          // Drawn colors are rounded to 8 bits, so variations within two levels do not count.
          expect(at(d + 1), lessThanOrEqualTo(at(d) + 0.021), reason: '${side * d} from the handle');
        }
      }
    });

    testWidgets('0–100 with feather 0: completely filled; 30–70 with feather 0: only the part in the middle', variant: _desktop, (tester) async {
      var f = await fill(tester, 0, 1, 0);
      for (var x = 26; x < 306; x++) {
        expect(f[x], greaterThan(0.95), reason: '$x');
      }
      f = await fill(tester, 0.3, 0.7, 0);
      for (var x = 20; x < 312; x++) {
        if ((x - 106).abs() < 9 || (x - 226).abs() < 9) continue;
        expect(f[x], x > 106 && x < 226 ? greaterThan(0.95) : lessThan(0.05), reason: '$x');
      }
    });

    testWidgets('a feather beyond the track is cut off: the highlights fade out on the left and have nothing on the right', variant: _desktop, (tester) async {
      final f = await fill(tester, 1, 1, 0.75);
      expect(f[300], greaterThan(0.9));
      expect(f[204], closeTo(0.5, 0.06));
      expect(f[80], lessThan(0.02));
      expect(f[20], lessThan(0.02));
    });
  });

  test('which handle moves', () {
    const thumb = Size(14, 14), box = Size(232, 24); // The track is 200 wide.
    Thumb? pick(double lo, double hi, double tap, double dx, {bool slideOnly = false, TextDirection dir = TextDirection.ltr}) =>
        selectRangeThumb(dir, RangeValues(lo, hi), tap, thumb, box, dx, slideOnly: slideOnly);

    // More than 7 px apart: the nearer one, whatever the direction.
    expect(pick(0.4, 0.5, 0.5, -3), Thumb.end);
    expect(pick(0.4, 0.5, 0.44, 3), Thumb.start);
    expect(pick(0.4, 0.44, 0.44, -3), Thumb.end);
    expect(pick(0.4, 0.44, 0.9, 0), Thumb.end);
    expect(pick(0.4, 0.44, 0.1, 0), Thumb.start);
    // Less than 7 px apart: within 24 px the direction decides, and nothing is chosen while there
    // is none. Farther away, the side decides.
    expect(pick(0.4, 0.43, 0.43, -3), Thumb.start);
    expect(pick(0.4, 0.43, 0.40, 3), Thumb.end);
    expect(pick(0.5, 0.5, 0.5, 0), isNull);
    expect(pick(0.5, 0.5, 0.5 + 23 / 200, 0), isNull);
    expect(pick(0.5, 0.5, 0.5 + 25 / 200, 0), Thumb.end);
    expect(pick(0.5, 0.5, 0.5 + 25 / 200, -3), Thumb.end);
    expect(pick(0.5, 0.5, 0.5 - 25 / 200, 3), Thumb.start);
    expect(pick(0.5, 0.5, 0.5, -3, dir: TextDirection.rtl), Thumb.end);
    expect(pick(0.5, 0.5, 0.5, 3, dir: TextDirection.rtl), Thumb.start);
    // Touch: nothing is chosen on the press. After a movement the rules above apply.
    expect(pick(0.4, 0.5, 0.5, 0, slideOnly: true), isNull);
    expect(pick(0.4, 0.5, 0.9, 0, slideOnly: true), isNull);
    expect(pick(0.4, 0.5, 0.9, -3, slideOnly: true), Thumb.end);
    expect(pick(0.5, 0.5, 0.5, 3, slideOnly: true), Thumb.end);
  });
}
