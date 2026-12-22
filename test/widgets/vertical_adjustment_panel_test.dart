// 竖向布局的工具面板与 developToolProvider（两种布局共用的「现在是哪个工具」）：
// - 点 tab、左右滑停下之后写它；别处改了它，tab 跟着走；打开时停在它那一页；
// - 离开局部调整清掉选中，离开仿制关掉取样，与横向布局相同；
// - 只有横向布局有的页（曲线）按第一个 tab 显示。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/retouch/retouch_tool_state.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/tool_icons.dart';
import 'package:e4pix/widgets/develop/vertical_adjustment_panel.dart';

const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_a');

void main() {
  late ProviderContainer c;
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('e4pix_vertical_panel_');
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

  testWidgets('点 tab：写进 developToolProvider', (tester) async {
    await pump(tester);
    expect((shown(tester), tool()), (DevelopTool.light, DevelopTool.light));
    for (final t in [DevelopTool.local, DevelopTool.dodgeBurn, DevelopTool.historyBrush, DevelopTool.light]) {
      await tapTab(tester, t);
      expect((shown(tester), tool()), (t, t));
    }
  });

  testWidgets('左右滑：停下之后写进 developToolProvider；没滑过去不写', (tester) async {
    setTool(DevelopTool.dodgeBurn);
    await pump(tester);
    expect(shown(tester), DevelopTool.dodgeBurn);
    final view = find.byType(TabBarView);
    final at = tester.getTopLeft(view) + const Offset(210, 12); // 分区标识那一行：没有滑块
    final g = await tester.startGesture(at);
    for (var i = 0; i < 4; i++) {
      await g.moveBy(const Offset(-20, 0));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(tool(), DevelopTool.dodgeBurn, reason: '还没松手');
    await g.up();
    await tester.pumpAndSettle();
    expect((shown(tester), tool()), (DevelopTool.dodgeBurn, DevelopTool.dodgeBurn), reason: '滑得不够，弹回来');

    await tester.flingFrom(at, const Offset(-200, 0), 1200);
    await tester.pumpAndSettle();
    expect((shown(tester), tool()), (DevelopTool.sponge, DevelopTool.sponge));
    await tester.flingFrom(at, const Offset(200, 0), 1200);
    await tester.pumpAndSettle();
    expect((shown(tester), tool()), (DevelopTool.dodgeBurn, DevelopTool.dodgeBurn));
  });

  testWidgets('打开时停在 developToolProvider 那一页；别处改了它，tab 跟着走', (tester) async {
    setTool(DevelopTool.spotRemove);
    await pump(tester);
    expect(shown(tester), DevelopTool.spotRemove);
    for (final t in [DevelopTool.light, DevelopTool.watermark, DevelopTool.local, DevelopTool.dodgeBurn]) {
      setTool(t);
      await tester.pumpAndSettle();
      expect((shown(tester), tool()), (t, t));
    }
  });

  testWidgets('卸掉再装上（全屏看图回来、换布局再换回来）：还是那一页', (tester) async {
    await pump(tester);
    await tapTab(tester, DevelopTool.sponge);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await pump(tester);
    expect((shown(tester), tool()), (DevelopTool.sponge, DevelopTool.sponge));
  });

  testWidgets('离开局部调整：清掉选中；减淡 / 加深、海绵的选中留着', (tester) async {
    await pump(tester);
    await tapTab(tester, DevelopTool.local);
    c.read(selectedLocalIdProvider.notifier).set(_localId);
    await tapTab(tester, DevelopTool.dodgeBurn);
    expect(c.read(selectedLocalIdProvider), isNull);

    c.read(selectedLocalIdProvider.notifier).set(_localId);
    await tapTab(tester, DevelopTool.sponge);
    expect(c.read(selectedLocalIdProvider), _localId);

    // 别处改了工具：同样清
    setTool(DevelopTool.local);
    await tester.pumpAndSettle();
    expect(c.read(selectedLocalIdProvider), _localId);
    setTool(DevelopTool.light);
    await tester.pumpAndSettle();
    expect(c.read(selectedLocalIdProvider), isNull);
  });

  testWidgets('离开仿制：关掉取样', (tester) async {
    setTool(DevelopTool.spotRemove);
    await pump(tester);
    c.read(retouchToolProvider.notifier).toggleSampling();
    expect(c.read(retouchToolProvider).sampling, isTrue);
    await tapTab(tester, DevelopTool.sponge);
    expect(c.read(retouchToolProvider).sampling, isFalse);
  });

  testWidgets('曲线页只有横向布局有：按第一个 tab 显示，不改它；点别的 tab 照常', (tester) async {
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
