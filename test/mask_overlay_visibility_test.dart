// 局部调整蒙版提示（红色）什么时候显示（5c 手测 D4：海绵的蒙版盖住效果，切到别的工具也不消失）：
// - 只显示选中项的蒙版；开关（面板上，快捷键默认 O）关掉时不显示。涂抹中看到的是真实的效果（阶段 7b）；开关关着、
//   而这个局部调整的效果还是中性的（画上去看不出来）时，涂抹期间临时显示（local_mask_live_stroke_test.dart ③）；
// - 减淡 / 加深 / 海绵页只显示这支画笔自己的项（切到另一支画笔时不带着上一支的蒙版）；
// - 只在局部调整、减淡 / 加深、海绵页上有 overlay（preview_area），快捷键也只在这些页上起作用。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/keybindings/develop_key_handler.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:e4pix/widgets/develop/sections/local/preset_brush_section.dart';

LocalAdjustment _local(String id, {String? preset, double param = 0}) => LocalAdjustment(
  id: NodeId(id),
  presetId: preset,
  components: const [BrushComponent(id: NodeId('c'))],
  effect: ParamsEffect(LocalParamValues({if (preset != null) _keyOf(preset): param})),
);

String _keyOf(String preset) =>
    brushToolPresets.firstWhere((p) => p.id == preset).paramKey ?? 'exposure';

void main() {
  test('只显示选中项；开关关掉时不显示', () {
    final l = _local('l_a');
    expect(LocalMaskOverlay.maskLocalToShow(selected: l, visible: true), l.id);
    expect(LocalMaskOverlay.maskLocalToShow(selected: l, visible: false), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: null, visible: true), isNull);
  });

  test('预设画笔：只显示这支画笔自己的项', () {
    final dodge = _local('l_dodge', preset: BrushToolPreset.dodgeId, param: 0.5);
    final desat = _local('l_desat', preset: BrushToolPreset.spongeId, param: -40);
    final gradient = _local('l_grad');
    bool isSat(LocalAdjustment l) => isPresetLocal(l, PresetBrush.saturate);
    bool isDesat(LocalAdjustment l) => isPresetLocal(l, PresetBrush.desaturate);
    bool isDodge(LocalAdjustment l) => isPresetLocal(l, PresetBrush.dodge);
    expect(LocalMaskOverlay.maskLocalToShow(selected: dodge, visible: true, isPresetItem: isDodge), dodge.id);
    // 减淡页上画完切到海绵页：选中的还是减淡那一项，不显示它的蒙版
    expect(LocalMaskOverlay.maskLocalToShow(selected: dodge, visible: true, isPresetItem: isDesat), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: gradient, visible: true, isPresetItem: isDesat), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: desat, visible: true, isPresetItem: isDesat), desat.id);
    expect(LocalMaskOverlay.maskLocalToShow(selected: desat, visible: true, isPresetItem: isSat), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: desat, visible: false, isPresetItem: isDesat), isNull);
  });

  testWidgets('快捷键 O：只在有蒙版提示的页面上切换显隐', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final c = ProviderContainer();
    addTearDown(c.dispose);
    late WidgetRef captured;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: Consumer(
          builder: (context, ref, _) {
            captured = ref;
            return const SizedBox();
          },
        ),
      ),
    );
    const o = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.keyO,
      logicalKey: LogicalKeyboardKey.keyO,
      timeStamp: Duration.zero,
    );
    KeyEventResult press() => handleDevelopKeyEvent(captured, o, c.read(keybindingServiceProvider));

    expect(c.read(maskOverlayVisibleProvider), isTrue);
    for (final tool in DevelopTool.values) {
      c.read(developToolProvider.notifier).set(tool);
      final before = c.read(maskOverlayVisibleProvider);
      final r = press();
      if (kMaskOverlayTools.contains(tool)) {
        expect(r, KeyEventResult.handled, reason: tool.name);
        expect(c.read(maskOverlayVisibleProvider), !before, reason: tool.name);
      } else {
        expect(r, KeyEventResult.ignored, reason: tool.name);
        expect(c.read(maskOverlayVisibleProvider), before, reason: tool.name);
      }
    }
    expect(kMaskOverlayTools, {DevelopTool.local, DevelopTool.dodgeBurn, DevelopTool.sponge, DevelopTool.historyRestore});
  });
}
