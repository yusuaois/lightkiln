// 减淡 / 加深、海绵面板列出自己画出来的项（5c 手测 D1 / D3：「减淡 1」等只在局部调整面板里看得到）：
// - 减淡 / 加深页列出减淡和加深的项，海绵页列出加饱和、降饱和的项，别的局部调整不列；
// - 点一项：选中它，并切到它的方向；强度滑块改的就是这一项；再点一次取消选中（下一笔另起一项）；
// - 每一行可以显隐、删除。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_section.dart';
import 'package:e4pix/widgets/develop/sections/local/preset_brush_section.dart';
import 'package:e4pix/widgets/develop/sections/shared.dart';

const _grid = SourceInfo(800, 600);

LocalAdjustment _item(String id, String preset, String key, double v) => LocalAdjustment(
  id: NodeId(id),
  presetId: preset,
  components: const [BrushComponent(id: NodeId('c'))],
  effect: ParamsEffect(LocalParamValues({key: v})),
);

void main() {
  late ProviderContainer c;
  late Directory dir;

  final dodge = _item('l_dodge', BrushToolPreset.dodgeId, 'exposure', 0.5);
  final burn = _item('l_burn', BrushToolPreset.burnId, 'exposure', -0.7);
  final desat = _item('l_desat', BrushToolPreset.spongeId, 'saturation', -40);
  final gradient = LocalAdjustment(
    id: const NodeId('l_grad'),
    components: const [LinearGradientComponent(id: NodeId('c_lin'), start: Vec2(0, 0), end: Vec2(0, 100))],
    effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_preset_items_');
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

  Future<void> pump(WidgetTester tester, {required bool sponge}) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(source: _grid, locals: [gradient, dodge, burn, desat]),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(body: SizedBox(width: 360, child: PresetBrushSection(sponge: sponge))),
        ),
      ),
    );
  }

  List<NodeId> rows(WidgetTester tester) => [
    for (final r in tester.widgetList<LocalRow>(find.byType(LocalRow))) c.read(documentProvider).doc!.locals[r.index].id,
  ];

  EditDocument doc() => c.read(documentProvider).doc!;

  testWidgets('减淡 / 加深页：列出减淡和加深的项；点一项选中并切到它的方向，强度改这一项', (tester) async {
    await pump(tester, sponge: false);
    expect(rows(tester), [dodge.id, burn.id]);
    expect(c.read(presetBrushProvider).dodgeBurn, PresetBrush.dodge);

    await tester.tap(find.byKey(ValueKey(burn.id)));
    await tester.pump();
    expect(c.read(selectedLocalIdProvider), burn.id);
    expect(c.read(presetBrushProvider).dodgeBurn, PresetBrush.burn);
    // 强度滑块显示并修改这一项（加深：参数为负，滑块是绝对值）
    final slider = tester.widget<DevelopSliderTile>(find.byType(DevelopSliderTile));
    expect(slider.value, closeTo(0.7, 1e-9));
    slider.onChanged(1.2);
    await tester.pump();
    expect(doc().localById(burn.id)!.paramValues!.valueOf('exposure'), closeTo(-1.2, 1e-9));
    expect(doc().localById(dodge.id)!.paramValues!.valueOf('exposure'), 0.5);

    // 再点一次：取消选中（下一笔另起一项）
    await tester.tap(find.byKey(ValueKey(burn.id)));
    await tester.pump();
    expect(c.read(selectedLocalIdProvider), isNull);
  });

  testWidgets('海绵页：只列海绵的项；显隐、删除', (tester) async {
    await pump(tester, sponge: true);
    expect(rows(tester), [desat.id]);
    await tester.tap(find.byKey(ValueKey(desat.id)));
    await tester.pump();
    expect(c.read(presetBrushProvider).sponge, PresetBrush.desaturate);

    await tester.tap(find.descendant(of: find.byKey(ValueKey(desat.id)), matching: find.byIcon(Icons.visibility_outlined)));
    await tester.pump();
    expect(doc().localById(desat.id)!.enabled, isFalse);

    await tester.tap(find.descendant(of: find.byKey(ValueKey(desat.id)), matching: find.byIcon(Icons.close)));
    await tester.pump();
    expect(doc().localById(desat.id), isNull);
    expect(rows(tester), isEmpty);
  });
}
