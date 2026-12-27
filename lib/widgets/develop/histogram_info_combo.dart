import 'dart:io' as io;
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../render/graph/shader_registry.dart';
import 'package:path/path.dart' as p;

import '../../core/document/document.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_typography.dart';
import '../../native/raw_bridge.dart';
import '../../services/debug/debug_log_service.dart';
import '../../state/providers.dart';
import '../app/file_name_text.dart';
import 'histogram_panel.dart';
import 'develop_misc_widgets.dart';

/// Histogram together with the photo info.
class HistogramInfoCombo extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;
  final ui.Image? sourceImage;
  final VoidCallback? onImport;

  const HistogramInfoCombo({
    super.key,
    required this.shaders,
    required this.sourceImage,
    this.onImport,
  });

  @override
  ConsumerState<HistogramInfoCombo> createState() => _HistogramInfoComboState();
}

class _HistogramInfoComboState extends ConsumerState<HistogramInfoCombo> {
  late final PageController _pageController;
  int _currentPage = 0;

  bool _hoverLeft = false;
  bool _hoverRight = false;

  bool get _isDesktop {
    return switch (Theme.of(context).platform) {
      TargetPlatform.android || TargetPlatform.iOS => false,
      _ => true,
    };
  }

  @override
  void initState() {
    super.initState();
    _pageController = PageController(initialPage: _currentPage);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  void _goToPage(int page) {
    _pageController.animateToPage(
      page,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
    setState(() => _currentPage = page);
  }

  @override
  Widget build(BuildContext context) {
    final params = ref.watch(debouncedDocumentProvider);
    final state = ref.watch(imageNotifierProvider);
    // When this photo cannot be opened, value is still the previous one: do not show its data.
    final image = state.hasError ? null : state.value;
    final isLoading = state.isLoading;
    final path = ref.watch(activeFilePathProvider);
    ref.watch(shotsNotifierProvider);

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildPageViewSection(params, image, isLoading, path),
        _buildActionBar(isLoading),
      ],
    );
  }

  Widget _buildPageViewSection(
    EditDocument? params,
    DecodedImageState? image,
    bool isLoading,
    String? path,
  ) {
    return SizedBox(
      height: 84,
      child: Stack(
        children: [
          PageView(
            controller: _pageController,
            onPageChanged: (p) => setState(() => _currentPage = p),
            children: [
              LiveHistogramPanel(
                shaders: widget.shaders,
                sourceImage: widget.sourceImage,
                params: params,
                height: 84,
                margin: const EdgeInsets.fromLTRB(14, 4, 14, 0),
              ),
              _buildInfoPage(context, image, isLoading, path),
            ],
          ),
          if (_isDesktop)
            Positioned(
              left: 0,
              top: 0,
              bottom: 0,
              child: _buildHoverArrow(
                isLeft: true,
                visible: _hoverLeft && _currentPage > 0,
                onTap: _currentPage > 0
                    ? () => _goToPage(_currentPage - 1)
                    : null,
                onHover: (h) => setState(() => _hoverLeft = h),
              ),
            ),
          if (_isDesktop)
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              child: _buildHoverArrow(
                isLeft: false,
                visible: _hoverRight && _currentPage < 1,
                onTap: _currentPage < 1
                    ? () => _goToPage(_currentPage + 1)
                    : null,
                onHover: (h) => setState(() => _hoverRight = h),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildActionBar(bool isLoading) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 2, 12, 4),
      child: Row(
        children: [
          IconButton(
            icon: Icon(
              io.Platform.isAndroid
                  ? Icons.folder_copy_outlined
                  : Icons.add_photo_alternate_outlined,
              size: 16,
            ),
            tooltip: io.Platform.isAndroid
                ? tr("folderImport")
                : tr("imageChoose"),
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: isLoading ? null : widget.onImport,
          ),
          const SizedBox(width: 8),
          const Expanded(child: RatingFlagBar(compact: true)),
          _DotIndicator(current: _currentPage, onTap: _goToPage),
        ],
      ),
    );
  }

  Widget _buildHoverArrow({
    required bool isLeft,
    required bool visible,
    VoidCallback? onTap,
    required ValueChanged<bool> onHover,
  }) {
    return MouseRegion(
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 150),
        opacity: visible ? 1.0 : 0.0,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            alignment: Alignment.center,
            padding: EdgeInsets.only(
              left: isLeft ? 6.0 : 0,
              right: !isLeft ? 6.0 : 0,
            ),
            child: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.pureBlack.withValues(alpha: 0.45),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.pureBlack.withValues(alpha: 0.2),
                    blurRadius: 4,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Icon(
                isLeft ? Icons.chevron_left : Icons.chevron_right,
                size: 20,
                color: Colors.white.withValues(alpha: 0.9),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInfoPage(
    BuildContext context,
    DecodedImageState? image,
    bool isLoading,
    String? path,
  ) {
    final exif = image?.metadata?.summary ?? '';
    final isPhone = MediaQuery.of(context).size.shortestSide < 600;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: path != null
                    ? FileNameText(p.basename(path), style: AppTypography.label)
                    : Text(
                        tr('imageNotChosen'),
                        style: AppTypography.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
              if (image != null && image.isPreliminary) ...[
                const SizedBox(width: 8),
                const SizedBox(
                  width: 9,
                  height: 9,
                  child: CircularProgressIndicator(
                    strokeWidth: 1.2,
                    color: AppColors.text2,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  tr('loadingHD'),
                  style: AppTypography.caption.copyWith(
                    color: AppColors.text2,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
          if (exif.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              exif,
              style: AppTypography.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
          if (image != null) ...[
            const SizedBox(height: 4),
            Text(
              [
                '${image.width}×${image.height}',
                if (!isPhone) '${image.bitsPerChannel}-bit',
                if (!isPhone && DebugLogService.instance.enabled) ...[
                  'decode ${image.decodeTime.inMilliseconds}ms',
                  'convert ${image.convertTime.inMilliseconds}ms',
                ],
              ].join(' · '),
              style: AppTypography.caption.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
                color: AppColors.text3,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }
}

/// Two tiny filled dots indicating which page is active.
class _DotIndicator extends StatelessWidget {
  final int current;
  final ValueChanged<int> onTap;

  const _DotIndicator({required this.current, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    // Each half of the cell is clickable at full height, larger than the visible dots.
    return Stack(
      children: [
        SizedBox(
          height: 28,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _Dot(active: current == 0, activeColor: primary),
              const SizedBox(width: 8),
              _Dot(active: current == 1, activeColor: primary),
            ],
          ),
        ),
        Positioned.fill(
          child: Row(
            children: [
              Expanded(child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => onTap(0))),
              Expanded(child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: () => onTap(1))),
            ],
          ),
        ),
      ],
    );
  }
}

class _Dot extends StatelessWidget {
  final bool active;
  final Color activeColor;
  const _Dot({required this.active, required this.activeColor});

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      width: active ? 16 : 6,
      height: 4,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(2),
        color: active
            ? activeColor
            : AppColors.outline,
      ),
    );
  }
}
