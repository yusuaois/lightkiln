// The tool panel of the vertical layout and developToolProvider, the current tool that both layouts
// share:
// - A tap on a tab or a finished swipe writes it. When something else changes it, the tab follows.
//   The panel opens on its page.
// - Leaving the local adjustments clears the selection and leaving the clone tool ends sampling, as
//   in the horizontal layout.
// - A page that only the horizontal layout has (curve) is shown as the first tab.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/tool_icons.dart';
import 'package:lightkiln/widgets/develop/vertical_adjustment_panel.dart';

const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_a');

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_vertical_panel_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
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

  Future<void> pump(WidgetTester tester) async {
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
            components: const [BrushComponent(id: NodeId('c_a'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(body: SizedBox(width: 390, height: 420, child: VerticalAdjustmentPanel(onChanged: (_) {}))),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  DevelopTool tool() => c.read(developToolProvider);
  void setTool(DevelopTool t) => c.read(developToolProvider.notifier).set(t);
  DevelopTool shown(WidgetTester tester) =>
      kDevelopToolOrder[tester.widget<TabBar>(find.byType(TabBar)).controller!.index];

  Future<void> tapTab(WidgetTester tester, DevelopTool t) async {
    final tab = find.descendant(of: find.byType(TabBar), matching: find.byIcon(developToolIcon(t)));
    await tester.ensureVisible(tab);
    await tester.pumpAndSettle();
    await tester.tap(tab);
    await tester.pumpAndSettle();
  }

  testWidgets('tapping a tab writes developToolProvider', (tester) async {
    await pump(tester);
    expect((shown(tester), tool()), (DevelopTool.light, DevelopTool.light));
    for (final t in [DevelopTool.local, DevelopTool.dodgeBurn, DevelopTool.historyBrush, DevelopTool.light]) {
      await tapTab(tester, t);
      expect((shown(tester), tool()), (t, t));
    }
  });

  testWidgets('swiping writes developToolProvider once it stops, and not when it springs back', (tester) async {
    setTool(DevelopTool.dodgeBurn);
    await pump(tester);
    expect(shown(tester), DevelopTool.dodgeBurn);
    final view = find.byType(TabBarView);
    final at = tester.getTopLeft(view) + const Offset(210, 12); // The row with the section label has no slider.
    final g = await tester.startGesture(at);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(-20, 0));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tool(), DevelopTool.dodgeBurn, reason: 'not released yet');
    await g.up();
    await tester.pumpAndSettle();
    expect((shown(tester), tool()), (DevelopTool.dodgeBurn, DevelopTool.dodgeBurn), reason: 'not far enough, springs back');

    await tester.flingFrom(at, const Offset(-200, 0), 1200);
    await tester.pumpAndSettle();
    expect((shown(tester), tool()), (DevelopTool.sponge, DevelopTool.sponge));
    await tester.flingFrom(at, const Offset(200, 0), 1200);
    await tester.pumpAndSettle();
    expect((shown(tester), tool()), (DevelopTool.dodgeBurn, DevelopTool.dodgeBurn));
  });

  testWidgets('opens on the page of developToolProvider; when something else changes it, the tab follows', (tester) async {
    setTool(DevelopTool.spotRemove);
    await pump(tester);
    expect(shown(tester), DevelopTool.spotRemove);
    for (final t in [DevelopTool.light, DevelopTool.watermark, DevelopTool.local, DevelopTool.dodgeBurn]) {
      setTool(t);
      await tester.pumpAndSettle();
      expect((shown(tester), tool()), (t, t));
    }
  });

  testWidgets('removed and mounted again (back from full screen, or the layout changed and changed back): still the same page', (tester) async {
    await pump(tester);
    await tapTab(tester, DevelopTool.sponge);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await pump(tester);
    expect((shown(tester), tool()), (DevelopTool.sponge, DevelopTool.sponge));
  });

  testWidgets('leaving the local adjustments clears the selection; the selections of dodge / burn and sponge stay', (tester) async {
    await pump(tester);
    await tapTab(tester, DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_localId);
    await tapTab(tester, DevelopTool.dodgeBurn);
    expect(c.read(selectedLocalIdProvider), isNull);

    c.read(selectedLocalIdProvider.notifier).set(_localId);
    await tapTab(tester, DevelopTool.sponge);
    expect(c.read(selectedLocalIdProvider), _localId);

    // The tool is changed elsewhere: clears it too.
    setTool(DevelopTool.local);
    await tester.pumpAndSettle();
    expect(c.read(selectedLocalIdProvider), _localId);
    setTool(DevelopTool.light);
    await tester.pumpAndSettle();
    expect(c.read(selectedLocalIdProvider), isNull);
  });

  testWidgets('leaving the clone tool ends sampling', (tester) async {
    setTool(DevelopTool.spotRemove);
    await pump(tester);
    c.read(retouchToolProvider.notifier).toggleSampling();
    expect(c.read(retouchToolProvider).sampling, isTrue);
    await tapTab(tester, DevelopTool.sponge);
    expect(c.read(retouchToolProvider).sampling, isFalse);
  });

  testWidgets('curve page, which only the horizontal layout has: shown as the first tab without changing the value; tapping other tabs works as usual', (tester) async {
    setTool(DevelopTool.curve);
    await pump(tester);
    expect((shown(tester), tool()), (kDevelopToolOrder.first, DevelopTool.curve));
    await tapTab(tester, DevelopTool.dodgeBurn);
    expect((shown(tester), tool()), (DevelopTool.dodgeBurn, DevelopTool.dodgeBurn));
    setTool(DevelopTool.curve);
    await tester.pumpAndSettle();
    expect((shown(tester), tool()), (kDevelopToolOrder.first, DevelopTool.curve));
  });
}
