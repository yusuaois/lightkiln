import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/theme/app_colors.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/neutral_slider.dart';
import '../core/theme/app_typography.dart';
import '../widgets/settings/tether_tiles.dart';
import '../widgets/settings/import_tiles.dart';
import '../widgets/settings/ai_tiles.dart';
import '../widgets/settings/theme_tiles.dart';
import '../widgets/settings/quality_tiles.dart';
import '../widgets/settings/editing_tiles.dart';
import '../widgets/settings/debug_tiles.dart';
import '../widgets/settings/about_tiles.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  static const _bottomRadius = BorderRadius.only(
    bottomLeft: Radius.circular(10),
    bottomRight: Radius.circular(10),
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Scaffold(
      backgroundColor: AppColors.surround,
      appBar: AppBar(
        title: Text(tr("settings")),
        backgroundColor: AppColors.surround,
        elevation: 0,
      ),
      // In wide windows the content is at most 720 wide and centered. The touch area of sliders
      // follows the platform (48 on touch screens).
      body: SliderTheme(
        data: SliderTheme.of(context).copyWith(
          overlayShape: HitOverlayShape(hit: AppSpacing.hitFor(Theme.of(context).platform)),
        ),
        child: LayoutBuilder(
          builder: (context, c) {
            final side = c.maxWidth > 744 ? (c.maxWidth - 720) / 2 : 12.0;
            return ListView(padding: EdgeInsets.fromLTRB(side, 12, side, 12), children: _buildSections());
          },
        ),
      ),
    );
  }

  List<Widget> _buildSections() {
    return [
      _SectionCard(
        title: tr("settingsTether"),
        children: const [
          TetherFolderTile(),
          ImportModeTiles(tileBorderRadius: _bottomRadius),
        ],
      ),
      const SizedBox(height: 12),
      _SectionCard(
        title: tr("aiColor"),
        children: const [AISettingsLink(tileBorderRadius: _bottomRadius)],
      ),
      const SizedBox(height: 12),
      _SectionCard(
        title: tr("settingsTheme"),
        children: const [ThemeTiles(tileBorderRadius: _bottomRadius)],
      ),
      const SizedBox(height: 12),
      _SectionCard(
        title: tr("settingsRender"),
        children: const [QualityTiles(tileBorderRadius: _bottomRadius)],
      ),
      const SizedBox(height: 12),
      _SectionCard(
        title: tr("settingsEditing"),
        children: const [EditingTiles(tileBorderRadius: _bottomRadius)],
      ),
      const SizedBox(height: 12),
      _SectionCard(
        title: tr('debug'),
        children: const [DebugModeTile(tileBorderRadius: _bottomRadius)],
      ),
      const SizedBox(height: 12),
      _SectionCard(
        title: tr('settingsAbout'),
        children: const [AboutTiles(tileBorderRadius: _bottomRadius)],
      ),
    ];
  }
}

class _SectionCard extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const _SectionCard({required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
            child: Text(
              title,
              style: AppTypography.title.copyWith(color: AppColors.text),
            ),
          ),
          for (int i = 0; i < children.length; i++) children[i],
        ],
      ),
    );
  }
}
