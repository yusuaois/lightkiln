// When the (red) mask hint of a local adjustment is shown.
//
// - Only for the selected item, and only while the switch is on (in the panel, key O by default).
//   With the switch off and a neutral effect it is shown while painting, see
//   local_mask_live_stroke_test.dart.
// - The dodge / burn and sponge pages show only items of their own brush, so switching brushes does
//   not carry over the mask of the previous one.
// - Only the local adjustment, dodge / burn and sponge pages have the overlay (preview_area), and
//   only there does the key work.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/keybindings/develop_key_handler.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';
import 'package:lightkiln/widgets/develop/sections/local/preset_brush_section.dart';

LocalAdjustment _local(String id, {String? preset, double param = 0}) => LocalAdjustment(
  id: NodeId(id),
  presetId: preset,
  components: const [BrushComponent(id: NodeId('c'))],
  effect: ParamsEffect(LocalParamValues({if (preset != null) _keyOf(preset): param})),
);

String _keyOf(String preset) =>
    brushToolPresets.firstWhere((p) => p.id == preset).paramKey ?? 'exposure';

void main() {
  test('shown only for the selected item, and not with the switch off', () {
    final l = _local('l_a');
    expect(LocalMaskOverlay.maskLocalToShow(selected: l, visible: true), l.id);
    expect(LocalMaskOverlay.maskLocalToShow(selected: l, visible: false), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: null, visible: true), isNull);
  });

  test('preset brush: shown only for items of this brush', () {
    final dodge = _local('l_dodge', preset: BrushToolPreset.dodgeId, param: 0.5);
    final desat = _local('l_desat', preset: BrushToolPreset.spongeId, param: -40);
    final gradient = _local('l_grad');
    bool isSat(LocalAdjustment l) => isPresetLocal(l, PresetBrush.saturate);
    bool isDesat(LocalAdjustment l) => isPresetLocal(l, PresetBrush.desaturate);
    bool isDodge(LocalAdjustment l) => isPresetLocal(l, PresetBrush.dodge);
    expect(LocalMaskOverlay.maskLocalToShow(selected: dodge, visible: true, isPresetItem: isDodge), dodge.id);
    // Painted on the dodge page, then switched to the sponge page: the dodge item is still
    // selected, but its mask is not shown.
    expect(LocalMaskOverlay.maskLocalToShow(selected: dodge, visible: true, isPresetItem: isDesat), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: gradient, visible: true, isPresetItem: isDesat), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: desat, visible: true, isPresetItem: isDesat), desat.id);
    expect(LocalMaskOverlay.maskLocalToShow(selected: desat, visible: true, isPresetItem: isSat), isNull);
    expect(LocalMaskOverlay.maskLocalToShow(selected: desat, visible: false, isPresetItem: isDesat), isNull);
  });

  testWidgets('key O toggles it only on pages with a mask hint', (tester) async {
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
