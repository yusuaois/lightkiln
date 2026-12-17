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
  late final List<DevelopTool> _toolOrder = [
    DevelopTool.light,
    DevelopTool.color,
    DevelopTool.hsl,
    DevelopTool.lut,
    DevelopTool.detail,
    DevelopTool.preset,
    DevelopTool.local,
    DevelopTool.dodgeBurn,
    DevelopTool.sponge,
    for (final k in RetouchToolKind.values) k.tool,
    DevelopTool.lens,
    DevelopTool.sr,
    DevelopTool.watermark,
  ];

  int get _totalTabs => _toolOrder.length;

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

  DevelopTool _toolForIndex(int index) => _toolOrder[index];

  @override
  void dispose() {
    _tabController.removeListener(_onTabChanged);
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final params =
        ref.watch(documentProvider.select((s) => s.doc))?.v1Global ??
        AdjustmentParams.neutral;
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
            _buildTabBarView(params),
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
                labelPadding: const EdgeInsets.symmetric(horizontal: 12),
                labelStyle: AppTypography.caption.copyWith(fontWeight: FontWeight.w600),
                unselectedLabelStyle: AppTypography.caption,
                labelColor: primary,
                unselectedLabelColor: AppColors.text2,
                tabs: [
                  tab(DevelopTool.light, tr("light")),
                  tab(DevelopTool.color, tr("color")),
                  tab(DevelopTool.hsl, tr("hsl")),
                  tab(DevelopTool.lut, 'LUT'),
                  tab(DevelopTool.detail, tr('detail')),
                  tab(DevelopTool.preset, tr("preset")),
                  tab(DevelopTool.local, tr("local")),
                  tab(DevelopTool.dodgeBurn, tr('dodgeBurnTitle')),
                  tab(DevelopTool.sponge, tr('spongeTitle')),
                  for (final k in RetouchToolKind.values) tab(k.tool, tr(k.titleKey)),
                  tab(DevelopTool.lens, tr("lens")),
                  tab(DevelopTool.sr, tr('superResolution')),
                  tab(DevelopTool.watermark, tr("watermark")),
                ],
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

  Widget _buildTabBarView(AdjustmentParams params) {
    return Expanded(
      child: TabBarView(
        controller: _tabController,
        children: [
          LightSection(
            params: params,
            onChanged: widget.onChanged,
            curveMode: CurveMode.overlay,
          ),
          WhiteBalanceColorSection(params: params, onChanged: widget.onChanged),
          HslSection(
            bands: params.hsl,
            onChanged: (b) => widget.onChanged(params.copyWith(hsl: b)),
          ),
          const LutSection(),
          LazyBuild(
            builder: (_) =>
                DetailSection(params: params, onChanged: widget.onChanged),
          ),
          LazyBuild(builder: (_) => const PresetGrid()),
          LazyBuild(builder: (_) => const LocalPanel()),
          LazyBuild(builder: (_) => const PresetBrushSection(sponge: false)),
          LazyBuild(builder: (_) => const PresetBrushSection(sponge: true)),
          for (final k in RetouchToolKind.values)
            LazyBuild(builder: (_) => RetouchSection(tool: k)),
          LazyBuild(builder: (_) => const LensSection()),
          LazyBuild(
            builder: (_) =>
                SrSection(params: params, onChanged: widget.onChanged),
          ),
          LazyBuild(builder: (_) => const WatermarkSection()),
        ],
      ),
    );
  }
}
