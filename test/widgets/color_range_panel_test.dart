// 「颜色范围」的面板：加上就开着取样，点一下照片多一个颜色；取的颜色一格一格列着，能去掉；「范围」一条滑块。
// 真的开发页、真的手势识别；预览区是替身：答什么、什么时候答由测试定
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/color/color_distance.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/sections/local/local_section.dart';
import 'package:e4pix/widgets/develop/sections/shared.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';
import '../helpers/translations.dart';

const _id = NodeId('l_a');
const _color = NodeId('c_color'), _brushId = NodeId('c_brush');

typedef _Rgb = ({double r, double g, double b});

const _red = [0.8, 0.2, 0.1], _green = [0.1, 0.7, 0.2], _blue = [0.1, 0.2, 0.9], _gray = [0.5, 0.5, 0.5];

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

ColorRangeComponent _range(List<List<double>> samples, {double range = 0.5}) =>
    ColorRangeComponent(id: _color, samples: samples, range: range);

LocalAdjustment _local(List<MaskComponent> components) =>
    LocalAdjustment(id: _id, components: components, effect: ParamsEffect(LocalParamValues(const {'exposure': 1})));

void main() {
  setUp(() => loadTranslations('zh-CN'));

  /// 开发页开在局部调整页；有局部调整时选中 [_id]，[select] 是选中的组件
  Future<DevelopHarness> open(
    WidgetTester tester,
    List<LocalAdjustment> locals, {
    Size size = const Size(1400, 900),
    NodeId? select = _color,
    SourceInfo? docSource,
  }) async {
    final h = await DevelopHarness.pump(tester, size: size, viewport: _Viewport.new);
    h.c.read(documentProvider.notifier).applyLoaded(EditDocument(source: docSource ?? h.source, locals: locals));
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    if (locals.isNotEmpty) {
      h.c.read(selectedLocalIdProvider.notifier).set(_id);
      if (select != null) h.c.read(selectedComponentIdProvider.notifier).set(select);
    }
    await h.settle();
    return h;
  }

  FakeViewport viewport(DevelopHarness h) => FakeViewport.of(h.c);
  DocumentState st(DevelopHarness h) => h.c.read(documentProvider);
  LocalAdjustment local(DevelopHarness h, [NodeId id = _id]) => st(h).doc!.localById(id)!;
  ColorRangeComponent rangeOf(DevelopHarness h, [NodeId component = _color]) =>
      local(h).componentById(component)! as ColorRangeComponent;
  ComponentSampleTarget? sampling(DevelopHarness h) => h.c.read(componentSampleProvider);
  int painted(DevelopHarness h) =>
      local(h).components.whereType<BrushComponent>().fold(0, (n, b) => n + b.strokes.length);

  Finder chip() => find.widgetWithText(PillChip, '取样', skipOffstage: false);
  Finder removes() => find.byTooltip('去掉这个颜色', skipOffstage: false);
  Finder rangeRow() => find.byWidgetPredicate((w) => w is MiniSlider && w.label == '范围', skipOffstage: false);
  Finder said(String text) => find.text(text, skipOffstage: false);

  const empty = '还没有颜色：点「取样」，再点一下照片';
  const some = '只影响和这些颜色相近的像素';
  const full = '最多 4 个颜色，去掉一个才能再取';
  const picking = '点一下照片，取那里的颜色';

  /// 面板上的「取样」
  Future<void> tapChip(DevelopHarness h) async {
    await h.tester.ensureVisible(chip());
    await h.tester.pump();
    await h.tester.tap(chip());
    await h.settle();
  }

  /// 照片上的位置（0–1）在屏幕上的点
  Offset on(DevelopHarness h, double fx, double fy) {
    final r = h.tester.getRect(find.byType(LocalMaskOverlay));
    return r.topLeft + Offset(r.width * fx, r.height * fy);
  }

  /// 点一下照片
  Future<void> click(DevelopHarness h, [double fx = 0.5, double fy = 0.5]) async {
    final g = await h.tester.createGesture(kind: PointerDeviceKind.mouse);
    await g.down(on(h, fx, fy));
    await h.tester.pump(const Duration(milliseconds: 30));
    await g.up();
    await g.removePointer();
    await h.settle();
  }

  /// 「取样」开着时点一下照片，读到 [rgb]
  Future<void> pick(DevelopHarness h, List<double> rgb) async {
    viewport(h).sampleColor = (r: rgb[0], g: rgb[1], b: rgb[2]);
    await tapChip(h);
    await click(h);
  }

  /// 读数由测试来答：每问一次多一个
  List<Completer<_Rgb?>> hold(DevelopHarness h) {
    final pending = <Completer<_Rgb?>>[];
    viewport(h).sampleAnswer = (_) {
      pending.add(Completer<_Rgb?>());
      return pending.last.future;
    };
    return pending;
  }

  /// 「加组件」菜单里点「颜色范围」
  Future<void> addFromMenu(DevelopHarness h) async {
    final menu = find.byTooltip('添加组件', skipOffstage: false);
    await h.tester.ensureVisible(menu);
    await h.tester.pump();
    await h.tester.tap(menu);
    await h.settle();
    await h.tester.tap(find.text('颜色范围').last);
    await h.settle();
  }

  group('取到的颜色写成什么', () {
    test('加在末尾，每个分量取到四位小数、收在 0–1；别的都不动', () {
      const before = ColorRangeComponent(
        id: _color,
        op: MaskOp.subtract,
        enabled: false,
        opacity: 0.4,
        samples: [_red],
        range: 0.37,
        metric: ColorMetric.srgb,
      );
      final c = applySampledColor(before, (r: 0.123449, g: 0.99996, b: -0.2)) as ColorRangeComponent;
      expect(c.samples, [
        _red,
        [0.1234, 1.0, 0.0],
      ]);
      expect(
        (c.id, c.op, c.enabled, c.opacity, c.range, c.metric),
        (_color, MaskOp.subtract, false, 0.4, 0.37, ColorMetric.srgb),
      );
      expect(withSampledColor(_range(const []), (r: 0.55555, g: 1.7, b: 0.00004)).samples, [
        [0.5556, 1.0, 0.0],
      ]);
    });

    test('已经有 4 个：原样（同一个对象）', () {
      final four = _range(const [_red, _green, _blue, _gray]);
      expect(four.samples, hasLength(kColorRangeMaxSamples));
      expect(applySampledColor(four, (r: 0.3, g: 0.3, b: 0.3)), same(four));
      final three = _range(const [_red, _green, _blue]);
      expect((applySampledColor(three, (r: 0.3, g: 0.3, b: 0.3)) as ColorRangeComponent).samples, hasLength(4));
    });
  });

  testWidgets('「添加组件」→「颜色范围」：已有组件时是相交，选中它，取样开着；点一下照片多一个颜色，一条历史，取样关了', (tester) async {
    final h = await open(tester, [
      _local([
        BrushComponent(id: _brushId, strokes: [_old]),
      ]),
    ], select: _brushId);
    final before = st(h).history.length;
    await addFromMenu(h);

    final added = local(h).components.last as ColorRangeComponent;
    expect(local(h).components, hasLength(2));
    expect((added.op, added.range, added.metric), (MaskOp.intersect, 0.5, ColorMetric.ycc));
    expect(added.samples, isEmpty);
    expect(st(h).history, hasLength(before + 1));
    expect(h.c.read(selectedComponentIdProvider), added.id);
    expect(sampling(h), ComponentSampleTarget(_id, added.id));
    expect(tester.widget<PillChip>(chip()).isActive, isTrue);
    expect(said(picking), findsOneWidget);
    expect(said(empty), findsNothing);
    expect(removes(), findsNothing);
    expect(rangeRow(), findsNothing);

    viewport(h).sampleColor = (r: 0.81234, g: 0.20006, b: 0.1);
    await click(h, 0.6, 0.4);
    expect(viewport(h).samples, hasLength(1));
    expect(rangeOf(h, added.id).samples, [
      [0.8123, 0.2001, 0.1],
    ]);
    expect(st(h).history, hasLength(before + 2));
    expect(sampling(h), isNull);
    expect(tester.widget<PillChip>(chip()).isActive, isFalse);
    expect(said(some), findsOneWidget);
    expect(said(picking), findsNothing);
    expect(removes(), findsOneWidget);
    final row = tester.widget<MiniSlider>(rangeRow());
    expect((row.value, row.min, row.max, row.formatter!(row.value)), (0.5, 0.0, 1.0, '50'));
    expect(painted(h), 1, reason: '没有多出笔画');
    await h.finish();
  });

  testWidgets('空的局部调整里加的颜色范围是相加', (tester) async {
    final h = await open(tester, [_local(const [])], select: null);
    await addFromMenu(h);
    final added = local(h).components.single as ColorRangeComponent;
    expect(added.op, MaskOp.add);
    expect(sampling(h), ComponentSampleTarget(_id, added.id));
    await h.finish();
  });

  testWidgets('新建的「颜色」：列表多一项「颜色 1」，选中它的颜色范围，取样开着；撤销一次就没有了，取样也关着', (tester) async {
    final h = await open(tester, const []);
    final palettes = find.byIcon(Icons.palette_outlined, skipOffstage: false).evaluate().length;
    final before = st(h).history.length;
    final button = find.widgetWithText(OutlinedButton, '颜色', skipOffstage: false);
    await tester.ensureVisible(button);
    await tester.pump();
    await tester.tap(button);
    await h.settle();

    final l = st(h).doc!.locals.single;
    final c = l.components.single as ColorRangeComponent;
    expect((c.op, c.range), (MaskOp.add, 0.5));
    expect(c.samples, isEmpty);
    expect(st(h).history, hasLength(before + 1));
    expect(h.c.read(selectedLocalIdProvider), l.id);
    expect(h.c.read(selectedComponentIdProvider), c.id);
    expect(sampling(h), ComponentSampleTarget(l.id, c.id));
    expect(said('颜色 1'), findsOneWidget);
    expect(find.byIcon(Icons.palette_outlined, skipOffstage: false).evaluate().length, greaterThan(palettes));
    expect(said(picking), findsOneWidget);

    // 点一下照片就有了第一个颜色
    viewport(h).sampleColor = (r: 0.2, g: 0.4, b: 0.6);
    await click(h);
    expect((st(h).doc!.locals.single.components.single as ColorRangeComponent).samples, [
      [0.2, 0.4, 0.6],
    ]);
    expect(st(h).history, hasLength(before + 2));

    h.c.read(documentProvider.notifier).undo();
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(st(h).doc!.locals, isEmpty);
    expect(sampling(h), isNull);
    h.c.read(documentProvider.notifier).redo();
    await h.settle();
    expect(st(h).doc!.locals, hasLength(1));
    expect(sampling(h), isNull, reason: '重做回来不会又开着');
    await h.finish();
  });

  testWidgets('新建之后马上撤销：局部调整没有了，取样关着', (tester) async {
    final h = await open(tester, const []);
    final button = find.widgetWithText(OutlinedButton, '颜色', skipOffstage: false);
    await tester.ensureVisible(button);
    await tester.pump();
    await tester.tap(button);
    await h.settle();
    expect(sampling(h), isNotNull);
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(st(h).doc!.locals, isEmpty);
    expect(sampling(h), isNull);
    await click(h);
    expect(viewport(h).samples, isEmpty);
    await h.finish();
  });

  testWidgets('取满 4 个之后没有「取样」、说明换了；去掉的是点的那一个，别的次序不变；去光之后只剩第一行', (tester) async {
    final h = await open(tester, [
      _local([
        BrushComponent(id: _brushId, strokes: [_old]),
        _range(const [_red]),
      ]),
    ]);
    expect(said(some), findsOneWidget);
    await pick(h, _green);
    await pick(h, _blue);
    expect(rangeOf(h).samples, [_red, _green, _blue]);
    expect(chip(), findsOneWidget);
    await pick(h, _gray);
    expect(rangeOf(h).samples, [_red, _green, _blue, _gray]);
    expect(chip(), findsNothing);
    expect(said(full), findsOneWidget);
    expect(said(some), findsNothing);
    expect(removes(), findsNWidgets(4));
    expect(sampling(h), isNull);
    // 色块就是取的颜色
    final swatches = tester
        .widgetList<Container>(
          find.byWidgetPredicate(
            (w) => w is Container && w.decoration is BoxDecoration && w.constraints?.maxWidth == 22,
            skipOffstage: false,
          ),
        )
        .map((w) => (w.decoration! as BoxDecoration).color!)
        .toList();
    expect(swatches, hasLength(4));
    for (final (i, s) in [_red, _green, _blue, _gray].indexed) {
      expect(
        [swatches[i].r, swatches[i].g, swatches[i].b, swatches[i].a],
        [closeTo(s[0], 1e-6), closeTo(s[1], 1e-6), closeTo(s[2], 1e-6), 1.0],
      );
    }

    var before = st(h).history.length;
    await tester.ensureVisible(removes().at(1));
    await tester.pump();
    await tester.tap(removes().at(1));
    await h.settle();
    expect(rangeOf(h).samples, [_red, _blue, _gray]);
    expect(st(h).history, hasLength(before + 1));
    expect(chip(), findsOneWidget);
    expect(said(some), findsOneWidget);

    before = st(h).history.length;
    for (var left = 3; left > 0; left--) {
      await tester.ensureVisible(removes().first);
      await tester.pump();
      await tester.tap(removes().first);
      await h.settle();
      expect(rangeOf(h).samples, hasLength(left - 1));
    }
    expect(st(h).history, hasLength(before + 3));
    expect(removes(), findsNothing);
    expect(rangeRow(), findsNothing);
    expect(said(empty), findsOneWidget);
    expect(chip(), findsOneWidget);
    expect(sampling(h), isNull, reason: '去光了不会自己开取样');
    await h.finish();
  });

  testWidgets('读数回来时已经有 4 个：不加，不留历史，取样关了', (tester) async {
    final h = await open(tester, [
      _local([
        _range(const [_red, _green, _blue]),
      ]),
    ]);
    await tapChip(h);
    final pending = hold(h);
    await click(h);
    expect(pending, hasLength(1));
    h.c
        .read(documentProvider.notifier)
        .apply(
          (d) => d.updateLocal(
            _id,
            (l) =>
                l.updateComponent(_color, (c) => (c as ColorRangeComponent).copyWith(samples: [...c.samples, _gray])),
          ),
        );
    await h.settle();
    // 取样还开着，但已经取满了：说的是「满了」
    expect(sampling(h), isNotNull);
    expect(said(full), findsOneWidget);
    expect(said(picking), findsNothing);
    expect(chip(), findsNothing);
    final doc = st(h).doc, history = st(h).history.length;
    pending[0].complete((r: 0.3, g: 0.3, b: 0.3));
    await h.settle();
    expect(st(h).doc, same(doc));
    expect(st(h).history, hasLength(history));
    expect(sampling(h), isNull);
    expect(tester.takeException(), isNull);
    await h.finish();
  });

  testWidgets('等读数的时候换了照片、删了组件、撤销掉加上它的那一步：不写，不抛错', (tester) async {
    final h = await open(tester, [
      _local([
        _range(const [_red]),
      ]),
    ]);
    await tapChip(h);
    var pending = hold(h);
    await click(h);
    h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
    await h.settle();
    expect(sampling(h), isNull);
    h.c
        .read(documentProvider.notifier)
        .applyLoaded(
          EditDocument(
            source: h.source,
            locals: [
              _local([
                _range(const [_red]),
              ]),
            ],
          ),
        );
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    h.c.read(selectedComponentIdProvider.notifier).set(_color);
    await h.settle();
    final docB = st(h).doc;
    pending[0].complete((r: 0.9, g: 0.9, b: 0.9));
    await h.settle();
    expect(st(h).doc, same(docB));

    // 删掉组件
    await tapChip(h);
    pending = hold(h);
    await click(h);
    expect(pending, hasLength(1));
    h.c.read(documentProvider.notifier).apply((d) => d.updateLocal(_id, (l) => l.removeComponent(_color)));
    await h.settle();
    expect(sampling(h), isNull);
    var after = st(h).doc;
    pending[0].complete((r: 0.9, g: 0.9, b: 0.9));
    await h.settle();
    expect(st(h).doc, same(after));

    // 从菜单加一个，等读数时撤销掉
    await addFromMenu(h);
    expect(sampling(h), isNotNull);
    pending = hold(h);
    await click(h);
    expect(pending, hasLength(1));
    h.c.read(documentProvider.notifier).undo();
    await h.settle();
    expect(sampling(h), isNull);
    after = st(h).doc;
    pending[0].complete((r: 0.9, g: 0.9, b: 0.9));
    await h.settle();
    expect(st(h).doc, same(after));
    expect(tester.takeException(), isNull);
    await h.finish();
  });

  group('拖「范围」', () {
    Future<(DevelopHarness, Rect)> opened(WidgetTester tester) async {
      final h = await open(tester, [
        _local([
          _range(const [_red]),
        ]),
      ]);
      await tester.ensureVisible(rangeRow());
      await h.settle();
      return (h, tester.getRect(find.descendant(of: rangeRow(), matching: find.byType(Slider))));
    }

    Offset at(Rect r, double v) => Offset(r.left + 16 + v * (r.width - 32), r.center.dy);

    testWidgets('一条历史，拖动中不加；数是 0.01 的整数倍；色块和说明不动', (tester) async {
      final (h, r) = await opened(tester);
      final before = st(h).history.length;
      final g = await tester.startGesture(at(r, 0.5), kind: PointerDeviceKind.mouse);
      await tester.pump();
      for (var i = 0; i < 8; i++) {
        await g.moveBy(Offset(0.3 * (r.width - 32) / 8, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(rangeOf(h).range, greaterThan(0.6), reason: '拖动中文档跟着变');
      expect(st(h).history, hasLength(before), reason: '拖动中不加历史');
      await g.up();
      await g.removePointer();
      await h.settle();
      final v = rangeOf(h).range;
      expect(v, closeTo(0.8, 0.011));
      expect((v * 100).round() / 100, v);
      expect(st(h).history, hasLength(before + 1));
      expect(rangeOf(h).samples, [_red]);
      final row = tester.widget<MiniSlider>(rangeRow());
      expect(row.formatter!(row.value), '${(v * 100).round()}');
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(rangeOf(h).range, 0.5);
      await h.finish();
    });

    testWidgets('拖动中面板被卸载：照样进历史', (tester) async {
      final (h, r) = await opened(tester);
      final before = st(h).history.length;
      final g = await tester.startGesture(at(r, 0.5), kind: PointerDeviceKind.mouse);
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await g.moveBy(Offset(-0.2 * (r.width - 32) / 4, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final dragged = rangeOf(h).range;
      expect(dragged, lessThan(0.4));
      h.c.read(developToolProvider.notifier).set(DevelopTool.light);
      await h.settle();
      await g.up();
      await g.removePointer();
      await h.settle();
      expect(rangeOf(h).range, dragged);
      expect(st(h).history, hasLength(before + 1));
      h.c.read(documentProvider.notifier).undo();
      await h.settle();
      expect(rangeOf(h).range, 0.5);
      await h.finish();
    });
  });

  testWidgets('只读：没有取样、色块、范围；读不懂的组件那一行照旧', (tester) async {
    final unknown = UnknownComponent(RawJson(const {'type': 'depthRange', 'id': 'c_depth', 'near': 0.2}));
    final h = await open(tester, [
      _local([
        _range(const [_red, _green]),
        unknown,
      ]),
    ], docSource: const SourceInfo(1000, 600));
    expect(st(h).readOnly, isTrue);
    expect(chip(), findsNothing);
    expect(removes(), findsNothing);
    expect(rangeRow(), findsNothing);
    expect(find.widgetWithText(OutlinedButton, '颜色', skipOffstage: false), findsNothing);
    expect(said('颜色范围'), findsOneWidget, reason: '组件那一行还在');
    expect(said('无法识别的项（原样保留）'), findsOneWidget);
    await h.finish();
  });

  testWidgets('选中读不懂的组件：没有多出来的控件', (tester) async {
    final unknown = UnknownComponent(RawJson(const {'type': 'depthRange', 'id': 'c_depth', 'near': 0.2}));
    final h = await open(tester, [
      _local([
        _range(const [_red]),
        unknown,
      ]),
    ], select: unknown.id);
    expect(chip(), findsNothing);
    expect(removes(), findsNothing);
    expect(rangeRow(), findsNothing);
    await h.finish();
  });

  for (final lang in ['zh-CN', 'en-US']) {
    testWidgets('手机竖屏的宽度（320）：四个新建的按钮、四个颜色都放得下（$lang）', (tester) async {
      loadTranslations(lang);
      final h = await open(tester, [
        _local([
          _range(const [_red, _green, _blue, _gray]),
        ]),
      ], size: const Size(320, 720));
      final buttons = find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is Row && w.children.whereType<Expanded>().length == 4,
          skipOffstage: false,
        ),
        matching: find.byType(OutlinedButton, skipOffstage: false),
        skipOffstage: false,
      );
      expect(buttons, findsNWidgets(4));
      for (final e
          in find
              .descendant(of: buttons, matching: find.byType(RichText, skipOffstage: false), skipOffstage: false)
              .evaluate()) {
        final p = e.renderObject! as RenderParagraph;
        expect(p.didExceedMaxLines, isFalse, reason: '按钮上的字没有被截掉：${p.text.toPlainText()}');
      }
      // 四个颜色排在一行里
      final tooltip = lang == 'zh-CN' ? '去掉这个颜色' : 'Remove this color';
      final xs = find.byTooltip(tooltip, skipOffstage: false);
      expect(xs, findsNWidgets(4));
      // 量的是能点到的那一块（手机上比画出来的 ✕ 大一圈）
      final hit = find.ancestor(of: xs, matching: find.byType(IconButton, skipOffstage: false));
      expect(hit, findsNWidgets(4));
      final rects = [for (var i = 0; i < 4; i++) tester.getRect(hit.at(i))];
      expect({for (final r in rects) r.center.dy.round()}, hasLength(1), reason: '四个颜色在同一行');
      for (final r in rects) {
        expect(r.size.shortestSide, greaterThanOrEqualTo(32), reason: '点得到');
        expect(r.right, lessThanOrEqualTo(320));
      }
      expect(tester.takeException(), isNull, reason: '没有溢出');
      await h.finish();
    });
  }
}
