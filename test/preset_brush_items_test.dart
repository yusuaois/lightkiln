// The dodge / burn and sponge panels list the items painted with them.
//
// - The dodge / burn page lists dodge and burn items, the sponge page items that raise or lower
//   saturation. Other local adjustments are not listed.
// - Tapping an item selects it and switches to its direction, and the strength slider changes that
//   item. Tapping it again deselects, so the next stroke starts a new item.
// - Every row can be hidden and deleted.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:lightkiln/widgets/develop/sections/local/preset_brush_section.dart';
import 'package:lightkiln/widgets/develop/sections/shared.dart';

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
    dir = Directory.systemTemp.createTempSync('lightkiln_preset_items_');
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

  testWidgets('dodge / burn page: lists dodge and burn items; tapping one selects it and switches to its direction, and the strength changes it', (tester) async {
    await pump(tester, sponge: false);
    expect(rows(tester), [dodge.id, burn.id]);
    expect(c.read(presetBrushProvider).dodgeBurn, PresetBrush.dodge);

    await tester.tap(find.byKey(ValueKey(burn.id)));
    await tester.pump();
    expect(c.read(selectedLocalIdProvider), burn.id);
    expect(c.read(presetBrushProvider).dodgeBurn, PresetBrush.burn);
    // The strength slider shows and changes this item. Burn has a negative parameter, and the
    // slider shows its absolute value.
    final slider = tester.widget<DevelopSliderTile>(find.byType(DevelopSliderTile));
    expect(slider.value, closeTo(0.7, 1e-9));
    slider.onChanged(1.2);
    await tester.pump();
    expect(doc().localById(burn.id)!.paramValues!.valueOf('exposure'), closeTo(-1.2, 1e-9));
    expect(doc().localById(dodge.id)!.paramValues!.valueOf('exposure'), 0.5);

    // Tapping again deselects, and the next stroke starts a new item.
    await tester.tap(find.byKey(ValueKey(burn.id)));
    await tester.pump();
    expect(c.read(selectedLocalIdProvider), isNull);
  });

  testWidgets('sponge page: lists only sponge items; hide and delete', (tester) async {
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
