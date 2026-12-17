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

/// 手机布局下的底部工具面板
class VerticalAdjustmentPanel extends ConsumerStatefulWidget {
  final ValueChanged<AdjustmentParams> onChanged;
  const VerticalAdjustmentPanel({super.key, required this.onChanged});

  @override
  ConsumerState<VerticalAdjustmentPanel> createState() =>
      _VerticalAdjustmentPanelState();
}

class _VerticalAdjustmentPanelState
    extends ConsumerState<VerticalAdjustmentPanel>
    with TickerProviderStateMixin {
  int get _totalTabs => kDevelopToolOrder.length;

  late final TabController _tabController;
  int _prevIndex = 0;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: _totalTabs, vsync: this);
    _tabController.addListener(_onTabChanged);
  }

  void _onTabChanged() {
    if (_tabController.indexIsChanging) return;
    final prev = _toolForIndex(_prevIndex);
    final next = _toolForIndex(_tabController.index);
    exitToolOnChange(ref, prev: prev, next: next);
    _prevIndex = _tabController.index;
  }

  DevelopTool _toolForIndex(int index) => kDevelopToolOrder[index];

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 文档只在 TabBarView 那一块里读：改一次参数只重建当前页，tab 行不跟着重建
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
    // 图标和横向布局的工具栏是同一套；tab 48 高
    Tab tab(DevelopTool t, String text) => Tab(
      height: AppSpacing.hitTouch,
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
          final params = ref.watch(documentProvider.select((s) => s.doc))?.v1Global ?? AdjustmentParams.neutral;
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
      DevelopTool.hsl => HslSection(bands: params.hsl, onChanged: (b) => widget.onChanged(params.copyWith(hsl: b))),
      DevelopTool.lut => const LutSection(),
      DevelopTool.detail => LazyBuild(builder: (_) => DetailSection(params: params, onChanged: widget.onChanged)),
      DevelopTool.preset => LazyBuild(builder: (_) => const PresetGrid()),
      DevelopTool.local => LazyBuild(builder: (_) => const LocalPanel()),
      DevelopTool.dodgeBurn => LazyBuild(builder: (_) => const PresetBrushSection(sponge: false)),
      DevelopTool.sponge => LazyBuild(builder: (_) => const PresetBrushSection(sponge: true)),
      DevelopTool.lens => LazyBuild(builder: (_) => const LensSection()),
      DevelopTool.sr => LazyBuild(builder: (_) => SrSection(params: params, onChanged: widget.onChanged)),
      DevelopTool.watermark => LazyBuild(builder: (_) => const WatermarkSection()),
      _ => const SizedBox.shrink(),
    };
  }
}
