// Sampling on the photo for the luminance range: tap the sampling button and then the photo, and it
// takes the luminance there. Uses the real develop screen and real gesture recognition. The preview
// area is a fake that records the requested point, and the test decides what it answers and when.
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/sections/shared.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';
import '../helpers/translations.dart';

const _id = NodeId('l_a'), _other = NodeId('l_b');
const _lum = NodeId('c_lum'), _brushId = NodeId('c_brush'), _gradId = NodeId('c_grad');
const _target = ComponentSampleTarget(_id, _lum);
const _mid = LumPresetCurve(LumPreset.midtones);

typedef _Rgb = ({double r, double g, double b});
_Rgb _gray(double v) => (r: v, g: v, b: v);

class _Viewport extends FakeViewport {
  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

final _old = Stroke(
  id: const NodeId('s_old'),
  points: StrokePoints.fromVecs(const [Vec2(100, 100), Vec2(300, 100)]),
  radius: 40,
  hardness: 0.5,
  flow: 1,
);

/// The gradient lies across the middle of the photo, from a quarter on the left to a quarter on the
/// right.
const _gradient = LinearGradientComponent(id: _gradId, start: Vec2(1500, 2000), end: Vec2(4500, 2000));

LuminanceRangeComponent _range([LumCurve curve = _mid, NodeId id = _lum]) =>
    LuminanceRangeComponent(id: id, op: MaskOp.intersect, curve: curve);

/// A local adjustment with a brush.
LocalAdjustment _painted([LumCurve curve = _mid, NodeId id = _id]) => LocalAdjustment(
  id: id,
  components: [
    BrushComponent(id: _brushId, strokes: [_old]),
    _range(curve),
  ],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

/// One without a brush: a gradient and a luminance range.
LocalAdjustment _graded([LumCurve curve = _mid, NodeId id = _id]) => LocalAdjustment(
  id: id,
  components: [_gradient, _range(curve)],
  effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
);

void main() {
  setUp(() => loadTranslations('zh-CN'));

  /// Opens the develop screen on the local adjustments page and selects [_id] and its luminance
  /// range.
  Future<DevelopHarness> open(WidgetTester tester, List<LocalAdjustment> locals) async {
    final h = await DevelopHarness.pump(tester, viewport: _Viewport.new);
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: locals));
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    h.c.read(selectedComponentIdProvider.notifier).set(_lum);
    await h.settle();
    return h;
  }

  FakeViewport viewport(DevelopHarness h) => FakeViewport.of(h.c);
  DocumentState st(DevelopHarness h) => h.c.read(documentProvider);
  LocalAdjustment local(DevelopHarness h, [NodeId id = _id]) => st(h).doc!.localById(id)!;
  LumCurve curveOf(DevelopHarness h, [NodeId component = _lum]) =>
      (local(h).componentById(component)! as LuminanceRangeComponent).curve;
  ComponentSampleTarget? sampling(DevelopHarness h) => h.c.read(componentSampleProvider);
  ComponentSampleNotifier sampler(DevelopHarness h) => h.c.read(componentSampleProvider.notifier);
  int painted(DevelopHarness h) =>
      local(h).components.whereType<BrushComponent>().fold(0, (n, b) => n + b.strokes.length);
  int starts(DevelopHarness h) => viewport(h).log.where((e) => e == 'start').length;

  Finder chip() => find.widgetWithText(PillChip, '取样', skipOffstage: false);
  bool lit(WidgetTester tester) => tester.widget<PillChip>(chip()).isActive;

  /// Taps the sampling button in the panel.
  Future<void> tapChip(DevelopHarness h) async {
    await h.tester.ensureVisible(chip());
    await h.tester.pump();
    await h.tester.tap(chip());
    await h.settle();
  }

  /// The area of the photo on screen. [fx] and [fy] are a position on the photo (0–1).
  Rect photo(DevelopHarness h) => h.tester.getRect(find.byType(LocalMaskOverlay));
  Offset on(DevelopHarness h, double fx, double fy) {
    final r = photo(h);
    return r.topLeft + Offset(r.width * fx, r.height * fy);
  }

  /// A point on screen in L0 output space.
  Offset l0(DevelopHarness h, Offset screen) => (screen - photo(h).topLeft) * (h.source.width / photo(h).width);
  void expectAsked(DevelopHarness h, Offset asked, Offset screen) =>
      expect((asked - l0(h, screen)).distance, lessThan(0.5), reason: '问的是 $asked，抬起处是 ${l0(h, screen)}');

  LocalMaskOverlayPainter painter(WidgetTester tester) => tester
      .widgetList<CustomPaint>(find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)))
      .map((p) => p.painter)
      .whereType<LocalMaskOverlayPainter>()
      .single;

  /// A tap.
  Future<void> click(
    DevelopHarness h,
    Offset at, {
    PointerDeviceKind kind = PointerDeviceKind.mouse,
    int pointer = 1,
  }) async {
    final g = await h.tester.createGesture(kind: kind, pointer: pointer);
    await g.down(at);
    await h.tester.pump(const Duration(milliseconds: 30));
    await g.up();
    if (kind == PointerDeviceKind.mouse) await g.removePointer();
    await h.settle();
  }

  /// Presses and drags ([steps] times by [step]) without releasing.
  Future<TestGesture> press(
    DevelopHarness h,
    Offset at, {
    PointerDeviceKind kind = PointerDeviceKind.touch,
    int pointer = 1,
    int steps = 0,
    Offset step = const Offset(12, 0),
  }) async {
    final g = await h.tester.createGesture(kind: kind, pointer: pointer);
    await g.down(at);
    await h.tester.pump(const Duration(milliseconds: 16));
    for (var i = 0; i < steps; i++) {
      await g.moveBy(step);
      await h.tester.pump(const Duration(milliseconds: 16));
    }
    return g;
  }

  /// The test answers the readouts. Each request adds one entry.
  List<Completer<_Rgb?>> hold(DevelopHarness h) {
    final pending = <Completer<_Rgb?>>[];
    viewport(h).sampleAnswer = (_) {
      pending.add(Completer<_Rgb?>());
      return pending.last.future;
    };
    return pending;
  }

  group('取到的数写成什么', () {
    test('两端是亮度 ± 0.10（收在 0–1），羽化 0.10，都是 0.01 的整数倍', () {
      expect(sampledLumRange(0.03), const LumCustomCurve(lo: 0, hi: 0.13, feather: 0.10));
      expect(sampledLumRange(0.437), const LumCustomCurve(lo: 0.34, hi: 0.54, feather: 0.10));
      expect(sampledLumRange(1), const LumCustomCurve(lo: 0.9, hi: 1, feather: 0.10));
      expect(sampledLumRange(0), const LumCustomCurve(lo: 0, hi: 0.10, feather: 0.10));
      expect(sampledLumRange(0.5), const LumCustomCurve(lo: 0.4, hi: 0.6, feather: 0.10));
      // Readouts out of range are clamped.
      expect(sampledLumRange(1.2), sampledLumRange(1));
      expect(sampledLumRange(-0.2), sampledLumRange(0));
      for (var i = 0; i <= 1000; i++) {
        final c = sampledLumRange(i / 1000);
        for (final v in [c.lo, c.hi, c.feather]) {
          expect((v * 100).round() / 100, v, reason: '${i / 1000}');
        }
        expect(c.lo, lessThanOrEqualTo(c.hi));
      }
    });

    test('亮度按 0.2126 / 0.7152 / 0.0722 加权；原来是哪一档、羽化是多少都不管', () {
      const custom = LumCustomCurve(lo: 0.2, hi: 0.9, feather: 0.5);
      for (final before in <LumCurve>[_mid, const LumPresetCurve(LumPreset.shadows), custom]) {
        final c = applySampledColor(_range(before), _gray(0.437)) as LuminanceRangeComponent;
        expect(c.curve, const LumCustomCurve(lo: 0.34, hi: 0.54, feather: 0.10));
        expect((c.id, c.op, c.enabled, c.opacity), (_lum, MaskOp.intersect, true, 1.0));
      }
      LumCurve of(_Rgb rgb) => (applySampledColor(_range(), rgb) as LuminanceRangeComponent).curve;
      expect(of((r: 1, g: 0, b: 0)), const LumCustomCurve(lo: 0.11, hi: 0.31, feather: 0.10));
      expect(of((r: 0, g: 1, b: 0)), const LumCustomCurve(lo: 0.62, hi: 0.82, feather: 0.10));
      expect(of((r: 0, g: 0, b: 1)), const LumCustomCurve(lo: 0, hi: 0.17, feather: 0.10));
    });

    test('不能取样的组件原样', () {
      const brush = BrushComponent(id: _brushId);
      expect(applySampledColor(brush, _gray(0.5)), same(brush));
      expect(applySampledColor(_gradient, _gray(0.5)), same(_gradient));
    });
  });

  testWidgets('点「取样」：按钮亮、说明换了字、光标是十字；点一下照片就写进去，一条历史，然后回到画笔', (tester) async {
    final h = await open(tester, [_painted()]);
    expect(lit(tester), isFalse);
    expect(find.text('点击照片选取亮度', skipOffstage: false), findsNothing);
    expect(viewport(h).armed, isNotNull);

    await tapChip(h);
    expect(sampling(h), _target);
    expect(lit(tester), isTrue);
    expect(find.text('点击照片选取亮度', skipOffstage: false), findsOneWidget);
    expect(viewport(h).armed, isNull, reason: '开着时不备画笔的会话');
    expect(h.c.read(activeBrushProvider).current, isNull, reason: '开着时画面上算没有画笔');

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, pointer: 9);
    await mouse.addPointer(location: on(h, 0.3, 0.3));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(on(h, 0.6, 0.4));
    await tester.pump();
    expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
    expect(painter(tester).cursor, isNotNull);

    viewport(h).sampleColor = _gray(0.437);
    final before = st(h).history.length;
    final at = on(h, 0.6, 0.4);
    await mouse.down(at);
    await tester.pump(const Duration(milliseconds: 30));
    expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
    await mouse.up();
    await h.settle();

    expectAsked(h, viewport(h).samples.single, at);
    expect(curveOf(h), const LumCustomCurve(lo: 0.34, hi: 0.54, feather: 0.10));
    expect(st(h).history, hasLength(before + 1));
    expect(sampling(h), isNull);
    expect(lit(tester), isFalse);
    expect(find.text('点击照片选取亮度', skipOffstage: false), findsNothing);
    expect(painted(h), 1, reason: '没有多出笔画');
    expect(starts(h), 0, reason: '预览区没有收到落笔');
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
    // Back to the brush: a ring, and the next press is a stroke.
    expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing);
    expect(viewport(h).armed, isNotNull);
    expect(h.c.read(activeBrushProvider).current, isNotNull);
    await mouse.down(at);
    await tester.pump(const Duration(milliseconds: 30));
    await mouse.up();
    await h.settle();
    expect(painted(h), 2);
    expect(starts(h), 1);
    expect(viewport(h).samples, hasLength(1));
    expect(curveOf(h), const LumCustomCurve(lo: 0.34, hi: 0.54, feather: 0.10));
    await h.finish();
  });

  testWidgets('再点一下「取样」就关：照片上照常画', (tester) async {
    final h = await open(tester, [_painted()]);
    await tapChip(h);
    expect(sampling(h), _target);
    await tapChip(h);
    expect(sampling(h), isNull);
    expect(lit(tester), isFalse);
    await click(h, on(h, 0.5, 0.5));
    expect(viewport(h).samples, isEmpty);
    expect(painted(h), 2);
    expect(curveOf(h), _mid);
    await h.finish();
  });

  testWidgets('画笔停在智能选区、主体：取样时不去算选区', (tester) async {
    for (final mode in [BrushMode.wand, BrushMode.subject]) {
      final h = await open(tester, [_painted()]);
      h.c.read(brushSettingsProvider.notifier).setMode(mode);
      await h.settle();
      var busy = 0;
      h.c.listen(brushSettingsProvider, (_, s) {
        if (s.wandBusy || s.samBusy) busy++;
      });
      await tapChip(h);
      viewport(h).sampleColor = _gray(0.8);
      await click(h, on(h, 0.4, 0.6));
      expect(busy, 0, reason: mode.name);
      expect(viewport(h).samples, hasLength(1), reason: mode.name);
      expect(curveOf(h), const LumCustomCurve(lo: 0.7, hi: 0.9, feather: 0.10));
      expect(local(h).components, hasLength(2));
      expect(sampling(h), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets('没有画笔的局部调整：有十字；取样时选中的还在、渐变没有动；关了之后点空处才取消选中', (tester) async {
    final h = await open(tester, [_graded()]);
    await tapChip(h);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, pointer: 9);
    await mouse.addPointer(location: on(h, 0.5, 0.1));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(on(h, 0.5, 0.15));
    await tester.pump();
    expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
    expect(painter(tester).cursor, isNotNull);

    // Press at the start of the gradient and drag away: the handle does not move, and the sample is
    // taken at the release.
    viewport(h).sampleColor = _gray(0.2);
    final before = st(h).history.length;
    final end = on(h, 0.4, 0.8);
    await mouse.down(on(h, 0.25, 0.5));
    await tester.pump(const Duration(milliseconds: 16));
    for (var i = 1; i <= 8; i++) {
      await mouse.moveTo(Offset.lerp(on(h, 0.25, 0.5), end, i / 8)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(painter(tester).cursor, isNotNull, reason: '拖着的时候十字跟着走');
    await mouse.up();
    await h.settle();
    expectAsked(h, viewport(h).samples.single, end);
    expect(local(h).componentById(_gradId), _gradient);
    expect(curveOf(h), const LumCustomCurve(lo: 0.1, hi: 0.3, feather: 0.10));
    expect(st(h).history, hasLength(before + 1));
    expect(h.c.read(selectedLocalIdProvider), _id);
    expect(h.c.read(selectedComponentIdProvider), _lum);
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
    expect(sampling(h), isNull);

    // Normal behavior: a tap on an empty spot deselects.
    await mouse.moveTo(on(h, 0.5, 0.1));
    await mouse.down(on(h, 0.5, 0.1));
    await tester.pump(const Duration(milliseconds: 30));
    await mouse.up();
    await h.settle();
    expect(h.c.read(selectedLocalIdProvider), isNull);
    expect(viewport(h).samples, hasLength(1));
  });

  testWidgets('没有画笔的局部调整：开着时点空处不取消选中（读不到也一样）', (tester) async {
    final h = await open(tester, [_graded()]);
    await tapChip(h);
    viewport(h).sampleAnswer = (_) async => null;
    final before = st(h).history.length;
    await click(h, on(h, 0.5, 0.1), kind: PointerDeviceKind.touch);
    expect(viewport(h).samples, hasLength(1));
    expect(h.c.read(selectedLocalIdProvider), _id);
    expect(curveOf(h), _mid);
    expect(st(h).history, hasLength(before));
    expect(sampling(h), _target, reason: '读不到：还开着，可以再点');
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
  });

  testWidgets('手指按下拖一段再抬起：取在抬起的地方', (tester) async {
    final h = await open(tester, [_painted()]);
    await tapChip(h);
    viewport(h).sampleColor = _gray(1);
    final from = on(h, 0.3, 0.5);
    final g = await press(h, from, steps: 8);
    expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
    expect(viewport(h).samples, isEmpty, reason: '抬起才取');
    await g.up();
    await h.settle();
    expectAsked(h, viewport(h).samples.single, from + const Offset(96, 0));
    expect(curveOf(h), const LumCustomCurve(lo: 0.9, hi: 1, feather: 0.10));
    expect(painted(h), 1);
    expect(starts(h), 0);
    expect(sampling(h), isNull);
    expect(painter(tester).cursor, isNull, reason: '手指抬起之后没有十字');
  });

  testWidgets('刚按下就落第二根手指：让给缩放，不取，还开着', (tester) async {
    final h = await open(tester, [_painted()]);
    await tapChip(h);
    final a = await press(h, on(h, 0.4, 0.5));
    final b = await press(h, on(h, 0.6, 0.5), pointer: 2);
    for (var i = 0; i < 6; i++) {
      await a.moveBy(const Offset(-10, 0));
      await b.moveBy(const Offset(10, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await a.up();
    await b.up();
    await h.settle();
    expect(viewport(h).samples, isEmpty);
    expect(sampling(h), _target);
    expect(lit(tester), isTrue);
    expect(curveOf(h), _mid);
    expect(painted(h), 1);
    expect(painter(tester).cursor, isNull);
  });

  testWidgets('指针被系统取消、拖到照片外面抬起：不取，还开着；之后点一下照常取', (tester) async {
    final h = await open(tester, [_painted()]);
    await tapChip(h);
    final g = await press(h, on(h, 0.4, 0.5), steps: 5);
    await g.cancel();
    await tester.pump(const Duration(milliseconds: 400));
    await h.settle();
    expect(viewport(h).samples, isEmpty);
    expect(sampling(h), _target);

    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
      final out = await press(h, on(h, 0.1, 0.5), kind: kind, pointer: 3);
      final outside = Offset(photo(h).left - 30, photo(h).center.dy);
      for (var i = 1; i <= 6; i++) {
        await out.moveTo(Offset.lerp(on(h, 0.1, 0.5), outside, i / 6)!);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await out.up();
      if (kind == PointerDeviceKind.mouse) await out.removePointer();
      await h.settle();
      expect(viewport(h).samples, isEmpty, reason: kind.name);
      expect(sampling(h), _target, reason: kind.name);
      expect(painter(tester).cursor, isNull, reason: kind.name);
    }
    expect(curveOf(h), _mid);
    expect(painted(h), 1);

    await click(h, on(h, 0.7, 0.7), kind: PointerDeviceKind.touch);
    expect(viewport(h).samples, hasLength(1));
    expect(sampling(h), isNull);
  });

  testWidgets('按着的时候应用切走：不取，还开着；回来之后这根手指抬起也不取', (tester) async {
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    final h = await open(tester, [_painted()]);
    await tapChip(h);
    final g = await press(h, on(h, 0.4, 0.5), steps: 6);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(viewport(h).samples, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await g.moveBy(const Offset(10, 0));
    await g.up();
    await h.settle();
    expect(viewport(h).samples, isEmpty);
    expect(sampling(h), _target);

    // The cancel comes first, then the app is left.
    final c = await press(h, on(h, 0.5, 0.5), steps: 4, pointer: 5);
    await c.cancel();
    await tester.pump(const Duration(milliseconds: 40));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await h.settle();
    expect(viewport(h).samples, isEmpty);
    expect(sampling(h), _target);
    expect(curveOf(h), _mid);
    expect(painted(h), 1);

    await click(h, on(h, 0.5, 0.5), kind: PointerDeviceKind.touch, pointer: 6);
    expect(viewport(h).samples, hasLength(1));
    expect(sampling(h), isNull);
  });

  testWidgets('触控笔模式：手指点一下不取，也不进全屏；笔点一下取', (tester) async {
    final h = await open(tester, [_painted()]);
    await h.c.read(stylusModeProvider.notifier).set(true);
    await h.settle();
    await tapChip(h);
    await click(h, on(h, 0.5, 0.5), kind: PointerDeviceKind.touch);
    expect(viewport(h).samples, isEmpty);
    expect(sampling(h), _target);
    expect(h.c.read(fullscreenPreviewProvider), isFalse);
    final at = on(h, 0.55, 0.45);
    await click(h, at, kind: PointerDeviceKind.stylus, pointer: 4);
    expectAsked(h, viewport(h).samples.single, at);
    expect(sampling(h), isNull);
    expect(curveOf(h), const LumCustomCurve(lo: 0.4, hi: 0.6, feather: 0.10));
    expect(painted(h), 1);
  });

  testWidgets('读数没回来：按钮还亮着，照片上不能落笔；又点一处，只写后一处的，一条历史', (tester) async {
    final h = await open(tester, [_painted()]);
    final before = st(h).history.length;

    // The earlier one returns first.
    await tapChip(h);
    var pending = hold(h);
    await click(h, on(h, 0.3, 0.3));
    expect(pending, hasLength(1));
    expect(sampling(h), _target);
    expect(lit(tester), isTrue);
    expect(viewport(h).armed, isNull);
    await click(h, on(h, 0.7, 0.7));
    expect(pending, hasLength(2));
    expect(painted(h), 1, reason: '等读数的时候点照片不是一笔');
    expect(starts(h), 0);
    pending[0].complete(_gray(0.1));
    await h.settle();
    expect(curveOf(h), _mid, reason: '前一处的作废');
    expect(sampling(h), _target);
    pending[1].complete(_gray(0.8));
    await h.settle();
    expect(curveOf(h), const LumCustomCurve(lo: 0.7, hi: 0.9, feather: 0.10));
    expect(st(h).history, hasLength(before + 1));
    expect(sampling(h), isNull);

    // The later one returns first.
    await tapChip(h);
    pending = hold(h);
    await click(h, on(h, 0.3, 0.3));
    await click(h, on(h, 0.7, 0.7));
    pending[1].complete(_gray(0.3));
    await h.settle();
    expect(curveOf(h), const LumCustomCurve(lo: 0.2, hi: 0.4, feather: 0.10));
    expect(sampling(h), isNull);
    pending[0].complete(_gray(0.9));
    await h.settle();
    expect(curveOf(h), const LumCustomCurve(lo: 0.2, hi: 0.4, feather: 0.10));
    expect(st(h).history, hasLength(before + 2));
    expect(painted(h), 1);
  });

  testWidgets('等读数的时候又按下了：前一次的作废，哪怕它在抬起之前就回来', (tester) async {
    final h = await open(tester, [_painted()]);
    final before = st(h).history.length;
    await tapChip(h);
    final pending = hold(h);
    await click(h, on(h, 0.3, 0.3), kind: PointerDeviceKind.touch);
    final g = await press(h, on(h, 0.6, 0.6), pointer: 2, steps: 3);
    pending[0].complete(_gray(0.1));
    await h.settle();
    expect(curveOf(h), _mid);
    expect(sampling(h), _target);
    expect(st(h).history, hasLength(before));
    await g.up();
    await h.settle();
    expect(pending, hasLength(2));
    pending[1].complete(_gray(0.8));
    await h.settle();
    expect(curveOf(h), const LumCustomCurve(lo: 0.7, hi: 0.9, feather: 0.10));
    expect(st(h).history, hasLength(before + 1));
    expect(sampling(h), isNull);
    expect(painted(h), 1);
  });

  testWidgets('读数没回来时关掉、关了又开：回来的不写', (tester) async {
    final h = await open(tester, [_painted()]);
    final before = st(h).history.length;
    await tapChip(h);
    final pending = hold(h);
    await click(h, on(h, 0.3, 0.3));
    await tapChip(h);
    expect(sampling(h), isNull);
    await tapChip(h);
    expect(sampling(h), _target);
    pending[0].complete(_gray(0.9));
    await h.settle();
    expect(curveOf(h), _mid);
    expect(st(h).history, hasLength(before));
    expect(sampling(h), _target, reason: '新开的这一次还开着');
  });

  testWidgets('读数回来之前换了照片（新的一张里有同样 id 的局部调整和组件）、删了组件：文档不变，不抛错', (tester) async {
    final h = await open(tester, [_painted()]);
    await tapChip(h);
    var pending = hold(h);
    await click(h, on(h, 0.3, 0.3));
    h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
    await h.settle();
    expect(sampling(h), isNull);
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: h.source, locals: [_painted()]));
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    h.c.read(selectedComponentIdProvider.notifier).set(_lum);
    await h.settle();
    expect(st(h).path, h.b);
    // Sampling is switched on again for the same component on the new photo.
    sampler(h).toggle(_id, _lum);
    await h.settle();
    final docB = st(h).doc, historyB = st(h).history.length;
    pending[0].complete(_gray(0.9));
    await h.settle();
    expect(st(h).doc, same(docB));
    expect(st(h).history, hasLength(historyB));
    expect(sampling(h), _target);

    // Delete the component.
    pending = hold(h);
    await click(h, on(h, 0.6, 0.6));
    expect(pending, hasLength(1));
    h.c.read(documentProvider.notifier).apply((d) => d.updateLocal(_id, (l) => l.removeComponent(_lum)));
    await h.settle();
    expect(sampling(h), isNull);
    final after = st(h).doc;
    pending[0].complete(_gray(0.9));
    await h.settle();
    expect(st(h).doc, same(after));
    expect(tester.takeException(), isNull);
  });

  group('自己关掉', () {
    Future<DevelopHarness> opened(WidgetTester tester, {List<LocalAdjustment>? locals}) async {
      final h = await open(tester, locals ?? [_painted(), _painted(_mid, _other)]);
      await tapChip(h);
      expect(sampling(h), _target);
      return h;
    }

    testWidgets('换照片', (tester) async {
      final h = await opened(tester);
      h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
      await h.settle();
      expect(sampling(h), isNull);
      h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.a)!);
      await h.settle();
      expect(sampling(h), isNull);
    });

    testWidgets('换选中的局部调整，再换回来', (tester) async {
      final h = await opened(tester);
      h.c.read(selectedLocalIdProvider.notifier).set(_other);
      await h.settle();
      expect(sampling(h), isNull);
      h.c.read(selectedLocalIdProvider.notifier).set(_id);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      await h.settle();
      expect(sampling(h), isNull);
      expect(lit(tester), isFalse);
    });

    testWidgets('换选中的组件，再换回来', (tester) async {
      final h = await opened(tester);
      h.c.read(selectedComponentIdProvider.notifier).set(_brushId);
      await h.settle();
      expect(sampling(h), isNull);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      await h.settle();
      expect(sampling(h), isNull);
      expect(lit(tester), isFalse);
      await click(h, on(h, 0.5, 0.5));
      expect(viewport(h).samples, isEmpty);
      expect(painted(h), 2, reason: '照片上是画笔');
      await h.finish();
    });

    testWidgets('组件删掉了', (tester) async {
      final h = await opened(tester);
      h.c.read(documentProvider.notifier).apply((d) => d.updateLocal(_id, (l) => l.removeComponent(_lum)));
      await h.settle();
      expect(sampling(h), isNull);
    });

    testWidgets('撤销掉了加上组件的那一步；重做回来也不会又开着', (tester) async {
      final h = await open(tester, [_painted()]);
      const added = NodeId('c_new');
      h.c
          .read(documentProvider.notifier)
          .apply((d) => d.updateLocal(_id, (l) => l.copyWith(components: [...l.components, _range(_mid, added)])));
      h.c.read(selectedComponentIdProvider.notifier).set(added);
      await h.settle();
      sampler(h).toggle(_id, added);
      await h.settle();
      expect(sampling(h), const ComponentSampleTarget(_id, added));
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(sampling(h), isNull);
      h.c.read(documentProvider.notifier).redo();
      await h.settle();
      expect(sampling(h), isNull);
    });

    testWidgets('文档成了只读', (tester) async {
      final h = await opened(tester);
      h.c
          .read(documentProvider.notifier)
          .applyLoaded(EditDocument(source: const SourceInfo(1000, 600), locals: [_painted()]));
      await h.settle();
      expect(st(h).readOnly, isTrue);
      expect(sampling(h), isNull);
    });

    testWidgets('离开局部调整页，再回来', (tester) async {
      final h = await opened(tester);
      h.c.read(developToolProvider.notifier).set(DevelopTool.light);
      await h.settle();
      expect(sampling(h), isNull);
      h.c.read(developToolProvider.notifier).set(DevelopTool.local);
      h.c.read(selectedLocalIdProvider.notifier).set(_id);
      h.c.read(selectedComponentIdProvider.notifier).set(_lum);
      await h.settle();
      expect(sampling(h), isNull);
      expect(lit(tester), isFalse);
    });

    testWidgets('进裁剪', (tester) async {
      final h = await opened(tester);
      h.c.read(cropEditModeProvider.notifier).set(true);
      await h.settle();
      expect(sampling(h), isNull);
      h.c.read(cropEditModeProvider.notifier).set(false);
      await h.settle();
      expect(sampling(h), isNull);
    });

    testWidgets('按 Esc；全屏里 Esc 是退出全屏，取样不动', (tester) async {
      final h = await opened(tester);
      expect(await tester.sendKeyDownEvent(LogicalKeyboardKey.escape), isTrue);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await h.settle();
      expect(sampling(h), isNull);
      expect(h.c.read(selectedLocalIdProvider), _id, reason: '一次只收一样');

      sampler(h).toggle(_id, _lum);
      h.c.read(fullscreenPreviewProvider.notifier).set(true);
      await h.settle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
      await h.settle();
      expect(h.c.read(fullscreenPreviewProvider), isFalse);
      expect(sampling(h), _target);
    });

    testWidgets('按安卓的返回键：只收起取样', (tester) async {
      final h = await opened(tester);
      await tester.binding.handlePopRoute();
      await h.settle();
      expect(sampling(h), isNull);
      expect(h.c.read(selectedLocalIdProvider), _id);
      expect(h.c.read(developToolProvider), DevelopTool.local);
      expect(find.byType(LocalMaskOverlay), findsOneWidget, reason: '还在开发页');
    });

    testWidgets('顶栏的取色器：开一个关一个', (tester) async {
      final h = await opened(tester);
      h.c.read(colorPickerModeProvider.notifier).set(true);
      await h.settle();
      expect(sampling(h), isNull);
      sampler(h).toggle(_id, _lum);
      await h.settle();
      expect(sampling(h), _target);
      expect(h.c.read(colorPickerModeProvider), isFalse);
    });
  });

  testWidgets('开着时改画笔大小的键、Alt 加右键拖都不做事；关了之后照常', (tester) async {
    final h = await open(tester, [_painted()]);
    double radius() => h.c.read(brushSettingsProvider).radius;
    final r = radius();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, pointer: 9, buttons: kSecondaryMouseButton);
    await mouse.addPointer(location: on(h, 0.5, 0.5));
    addTearDown(mouse.removePointer);

    Future<void> key(LogicalKeyboardKey k, String character) async {
      await tester.sendKeyDownEvent(k, character: character);
      await tester.sendKeyUpEvent(k);
      await tester.pump();
    }

    /// Drags sideways with the right button while Alt is held.
    Future<void> altDrag() async {
      await mouse.moveTo(on(h, 0.5, 0.5));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      await mouse.down(on(h, 0.5, 0.5));
      for (var i = 0; i < 6; i++) {
        await mouse.moveBy(const Offset(15, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await mouse.up();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await h.settle();
    }

    await tapChip(h);
    await mouse.moveTo(on(h, 0.5, 0.5));
    await tester.pump();
    await key(LogicalKeyboardKey.bracketRight, ']');
    expect(radius(), r);
    await key(LogicalKeyboardKey.bracketLeft, '[');
    expect(radius(), r);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();
    expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair, reason: '还是十字（减号只画在圈上）');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await altDrag();
    expect(radius(), r);
    expect(viewport(h).samples, isEmpty, reason: '右键不取样');
    expect(sampling(h), _target);
    expect(painted(h), 1);

    // All of these work again once it is off.
    await tapChip(h);
    await mouse.moveTo(on(h, 0.5, 0.5));
    await tester.pump();
    await key(LogicalKeyboardKey.bracketRight, ']');
    expect(radius(), greaterThan(r));
    final bigger = radius();
    await altDrag();
    expect(radius(), isNot(bigger));
    expect(painted(h), 1);
    await h.finish();
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets('一根手指还拖着渐变的手柄时点了「取样」：这一次拖动照常做完，一条历史，之后才是十字', (tester) async {
    final h = await open(tester, [_graded()]);
    final before = st(h).history.length;
    // The end of the gradient.
    final from = on(h, 0.75, 0.5);
    final g = await press(h, from, steps: 5, step: const Offset(0, 12));
    final moved = (local(h).componentById(_gradId)! as LinearGradientComponent).end;
    expect(moved.y, greaterThan(2000 + 100), reason: '手柄在跟着走');
    // During the drag, the other hand selects the luminance range again and taps the sampling
    // button.
    h.c.read(selectedComponentIdProvider.notifier).set(_lum);
    await h.settle();
    sampler(h).toggle(_id, _lum);
    await h.settle();
    expect(sampling(h), _target);
    for (var i = 0; i < 5; i++) {
      await g.moveBy(const Offset(0, 12));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await h.settle();
    final end = (local(h).componentById(_gradId)! as LinearGradientComponent).end;
    expect(end.y, greaterThan(moved.y + 100), reason: '点了「取样」之后这一次拖动还在继续');
    expect(end.x, closeTo(4500, 1));
    expect(st(h).history, hasLength(before + 1));
    expect(viewport(h).samples, isEmpty, reason: '这一下抬起不是取样');
    expect(sampling(h), _target);
    expect(curveOf(h), _mid);

    // Now it is a cross: a press at the same place no longer drags the handle.
    final at = on(h, 0.75, 0.5) + const Offset(0, 120);
    final again = await press(h, at, steps: 4, step: const Offset(0, -12));
    expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
    await again.up();
    await h.settle();
    expect((local(h).componentById(_gradId)! as LinearGradientComponent).end, end);
    expectAsked(h, viewport(h).samples.single, at + const Offset(0, -48));
    expect(curveOf(h), const LumCustomCurve(lo: 0.4, hi: 0.6, feather: 0.10));
    expect(st(h).history, hasLength(before + 2));
    expect(sampling(h), isNull);
  });

  testWidgets('一笔还在画的时候开了取样：这一笔照常画完，之后才是十字', (tester) async {
    final h = await open(tester, [_painted()]);
    final g = await press(h, on(h, 0.3, 0.5), steps: 5);
    expect(starts(h), 1);
    sampler(h).toggle(_id, _lum);
    await h.settle();
    expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing, reason: '画着的时候不换');
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await h.settle();
    expect(painted(h), 2);
    expect(viewport(h).strokes.single.committed, isNotNull);
    expect(viewport(h).samples, isEmpty);
    expect(sampling(h), _target);
    await click(h, on(h, 0.6, 0.6), kind: PointerDeviceKind.touch, pointer: 2);
    expect(viewport(h).samples, hasLength(1));
    expect(painted(h), 2);
    expect(sampling(h), isNull);
    await h.finish();
  });

  testWidgets('按下之后让给了缩放、按着的时候画布没有了：取样关掉之后是画笔的圈，不是十字', (tester) async {
    final h = await open(tester, [_painted(), _graded(_mid, _other)]);
    await tapChip(h);
    final a = await press(h, on(h, 0.4, 0.5));
    final b = await press(h, on(h, 0.6, 0.5), pointer: 2);
    await b.moveBy(const Offset(20, 0));
    await a.up();
    await b.up();
    await h.settle();
    expect(painter(tester).cursorStyle, LocalCursorStyle.crosshair);
    sampler(h).close();
    await h.settle();
    expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing);

    await tapChip(h);
    final g = await press(h, on(h, 0.4, 0.5), kind: PointerDeviceKind.mouse, pointer: 3, steps: 3);
    h.c.read(selectedLocalIdProvider.notifier).set(_other);
    await h.settle();
    await g.up();
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    await h.settle();
    expect(sampling(h), isNull);
    expect(painter(tester).cursorStyle, LocalCursorStyle.brushRing);
    expect(painter(tester).cursor, isNull);
  });

  for (final how in ['Esc', '安卓的返回键', '另一根手指再点一下「取样」']) {
    testWidgets('没有画笔的局部调整：按着照片的时候取样关掉了（$how），照片上不留光标，之后的每一笔都在', (tester) async {
      final h = await open(tester, [_graded(), _painted(_mid, _other)]);
      await tapChip(h);
      final g = await press(h, on(h, 0.6, 0.6), steps: 4);
      expect(painter(tester).cursor, isNotNull);
      switch (how) {
        case 'Esc':
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        case '安卓的返回键':
          await tester.binding.handlePopRoute();
        default:
          await tester.tap(chip(), pointer: 7);
      }
      await h.settle();
      expect(sampling(h), isNull);
      await g.up();
      await h.settle();
      expect(viewport(h).samples, isEmpty);
      expect(painter(tester).cursor, isNull);

      h.c.read(selectedLocalIdProvider.notifier).set(_other);
      await h.settle();
      expect(painter(tester).cursor, isNull);
      for (final (i, y) in [0.3, 0.5].indexed) {
        final stroke = await press(h, on(h, 0.3, y), pointer: 20 + i, steps: 8);
        await stroke.up();
        await h.settle();
        // One stroke was there before.
        expect((local(h, _other).components.first as BrushComponent).strokes, hasLength(i + 2));
      }
      await h.finish();
    });
  }

  testWidgets('减淡、加深页没有取样；在那里画不受上一页开过取样的影响', (tester) async {
    final h = await open(tester, [_painted()]);
    await tapChip(h);
    h.c.read(developToolProvider.notifier).set(DevelopTool.dodgeBurn);
    await h.settle();
    expect(sampling(h), isNull);
    expect(chip(), findsNothing);
    await click(h, on(h, 0.5, 0.5));
    expect(viewport(h).samples, isEmpty);
    expect(starts(h), 1);
    await h.finish();
  });
}
