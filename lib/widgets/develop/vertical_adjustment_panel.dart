import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/adjustment_params.dart';
import '../../core/models/v1_document_interop.dart';
import '../../retouch/retouch_section.dart';
import '../../retouch/retouch_tool_state.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../state/providers.dart';
import 'develop_sections.dart';
import 'tool_icons.dart';

/// Tool panel at the bottom of the phone layout. The current tool is only in [developToolProvider],
/// shared with the landscape layout: tabs and swipes write it when they settle, and the tabs follow
/// changes from elsewhere.
class VerticalAdjustmentPanel extends ConsumerStatefulWidget {
  final ValueChanged<ParamsEdit> onChanged;
  const VerticalAdjustmentPanel({super.key, required this.onChanged});

  /// How much higher the tab row is at the current system font size than at scale 1.
  static double tabGrowth(BuildContext context) {
    final fontSize = AppTypography.caption.fontSize!;
    return math.max(0.0, MediaQuery.textScalerOf(context).scale(fontSize) - fontSize);
  }

  @override
  ConsumerState<VerticalAdjustmentPanel> createState() =>
      _VerticalAdjustmentPanelState();
}

class _VerticalAdjustmentPanelState
    extends ConsumerState<VerticalAdjustmentPanel>
    with TickerProviderStateMixin {
  late final TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: kDevelopToolOrder.length,
      initialIndex: _indexOf(ref.read(developToolProvider)),
      vsync: this,
    );
    _tabController.addListener(_onTabChanged);
  }

  /// Tab of [tool]. Tools without a tab here (curves, only in landscape) use the first.
  static int _indexOf(DevelopTool tool) => math.max(0, kDevelopToolOrder.indexOf(tool));

  void _onTabChanged() {
    final index = _tabController.index;
    if (_indexOf(ref.read(developToolProvider)) == index) return;
    ref.read(developToolProvider.notifier).set(kDevelopToolOrder[index]);
  }

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(developToolProvider, (prev, next) {
      exitToolOnChange(ref, prev: prev, next: next);
      final index = _indexOf(next);
      if (index != _tabController.index) _tabController.animateTo(index);
    });
    // Read the global parameters only inside the TabBarView: a change then rebuilds the current
    // page and not the tabs.
    final overlay = ref.watch(activeOverlayProvider);
    final microBar = overlay.buildMicroBar(
      context,
      () => ref.read(activeOverlayProvider.notifier).close(),
    );

    return Container(
      color: AppColors.surface,
      child: Column(
        children: [
          if (microBar != null) microBar else _buildTabBar(),
          if (microBar != null)
            const Expanded(child: SizedBox.shrink())
          else
            _buildTabBarView(),
        ],
      ),
    );
  }

  Widget _buildTabBar() {
    final primary = Theme.of(context).colorScheme.primary;
    // Same icons as the toolbar in landscape. Tabs are 48 high and grow with the system font size.
    final height = AppSpacing.hitTouch + VerticalAdjustmentPanel.tabGrowth(context);
    Tab tab(DevelopTool t, String text) => Tab(
      height: height,
      iconMargin: const EdgeInsets.only(bottom: 2),
      icon: Icon(developToolIcon(t), size: 18),
      text: text,
    );
    return Container(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: AppColors.hairline)),
      ),
      child: Row(
        children: [
          Expanded(
            child: MediaQuery.removePadding(
              context: context,
              child: TabBar(
                controller: _tabController,
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                indicatorSize: TabBarIndicatorSize.label,
                indicator: UnderlineTabIndicator(
                  borderSide: BorderSide(color: primary, width: 2),
                  borderRadius: BorderRadius.circular(1),
                ),
                dividerColor: Colors.transparent,
                labelPadding: const EdgeInsets.symmetric(horizontal: 13),
                labelStyle: AppTypography.caption.copyWith(fontWeight: FontWeight.w600),
                unselectedLabelStyle: AppTypography.caption,
                labelColor: primary,
                unselectedLabelColor: AppColors.text2,
                tabs: [for (final t in kDevelopToolOrder) tab(t, developToolTitle(t))],
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.history, size: 20),
            tooltip: tr('history'),
            onPressed: () => showHistoryPanelSheet(context, ref),
          ),
          IconButton(
            icon: const Icon(Icons.refresh, size: 20),
            tooltip: tr("reset"),
            onPressed: () => resetDocument(ref),
          ),
        ],
      ),
    );
  }

  Widget _buildTabBarView() {
    return Expanded(
      child: Consumer(
        builder: (context, ref, _) {
          final params = ref.watch(documentProvider.select((s) => s.doc?.v1Global)) ?? AdjustmentParams.neutral;
          return TabBarView(
            controller: _tabController,
            children: [for (final t in kDevelopToolOrder) _page(t, params)],
          );
        },
      ),
    );
  }

  Widget _page(DevelopTool t, AdjustmentParams params) {
    final retouch = RetouchToolKind.ofTool(t);
    if (retouch != null) return LazyBuild(builder: (_) => RetouchSection(tool: retouch));
    return switch (t) {
      DevelopTool.light => LightSection(params: params, onChanged: widget.onChanged, curveMode: CurveMode.overlay),
      DevelopTool.color => WhiteBalanceColorSection(params: params, onChanged: widget.onChanged),
      DevelopTool.hsl => HslSection(bands: params.hsl, onChanged: (edit) => widget.onChanged((p) => p.copyWith(hsl: edit(p.hsl)))),
      DevelopTool.lut => const LutSection(),
      DevelopTool.detail => LazyBuild(builder: (_) => DetailSection(params: params, onChanged: widget.onChanged)),
      DevelopTool.preset => LazyBuild(builder: (_) => const PresetGrid()),
      DevelopTool.local => LazyBuild(builder: (_) => const LocalPanel()),
      DevelopTool.dodgeBurn => LazyBuild(builder: (_) => const PresetBrushSection(sponge: false)),
      DevelopTool.sponge => LazyBuild(builder: (_) => const PresetBrushSection(sponge: true)),
      DevelopTool.historyRestore => LazyBuild(builder: (_) => const HistoryRestoreSection()),
      DevelopTool.lens => LazyBuild(builder: (_) => const LensSection()),
      DevelopTool.sr => LazyBuild(builder: (_) => SrSection(params: params, onChanged: widget.onChanged)),
      DevelopTool.watermark => LazyBuild(builder: (_) => const WatermarkSection()),
      _ => const SizedBox.shrink(),
    };
  }
}
