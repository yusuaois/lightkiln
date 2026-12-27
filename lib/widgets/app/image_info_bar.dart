import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../native/raw_bridge.dart';
import '../../state/providers.dart';
import '../develop/develop_misc_widgets.dart';
import 'file_name_text.dart';

/// Info about the current photo in portrait layout: capture data, size, loading state and import
/// button, with rating, flag and file name in a second row.
class ImageInfoBar extends ConsumerWidget {
  final VoidCallback? onImport;

  const ImageInfoBar({super.key, this.onImport});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(imageNotifierProvider);
    final image = state.value;
    // When this photo cannot be opened, [image] is still the previous one: do not show its data.
    final opened = state.hasError ? null : image;
    final path = ref.watch(activeFilePathProvider);
    final name = path == null ? null : p.basename(path);
    final exif = opened?.metadata?.summary ?? '';
    final info = Text(
      image == null ? name ?? tr('imageNotChosen') : (exif.isEmpty ? tr('noCameraInfo') : exif),
      style: AppTypography.caption.copyWith(color: image != null && exif.isEmpty ? AppColors.text3 : null),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      decoration: const BoxDecoration(color: Colors.transparent),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                // Too long for narrow phones: a tap shows the whole line.
                child: exif.isEmpty
                    ? info
                    : Tooltip(
                        message: exif,
                        triggerMode: TooltipTriggerMode.tap,
                        showDuration: const Duration(seconds: 4),
                        excludeFromSemantics: true,
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 32),
                          alignment: Alignment.centerLeft,
                          child: info,
                        ),
                      ),
              ),
              if (opened != null) ...[
                const SizedBox(width: 8),
                Text(
                  '${opened.width}×${opened.height}',
                  style: AppTypography.caption.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: AppColors.text3,
                  ),
                ),
                if (opened.isPreliminary) ...[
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
              if (image != null) ...[
                const SizedBox(width: 8),
                IconButton(
                  icon: Icon(
                    Platform.isAndroid
                        ? Icons.folder_copy_outlined
                        : Icons.add_photo_alternate_outlined,
                    size: 18,
                  ),
                  tooltip: Platform.isAndroid
                      ? tr("folderImport")
                      : tr("imageChoose"),
                  padding: EdgeInsets.zero,
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  onPressed: state.isLoading ? null : onImport,
                ),
              ],
            ],
          ),
          if (image != null)
            LayoutBuilder(
              builder: (context, box) => Row(
                children: [
                  // Rating and flag come first and shrink when they do not fit. The file name gets
                  // the rest.
                  ConstrainedBox(constraints: BoxConstraints(maxWidth: box.maxWidth), child: const RatingFlagBar()),
                  if (name != null)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.only(left: AppSpacing.md, right: AppSpacing.sm),
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: FileNameText(name, style: AppTypography.caption.copyWith(color: AppColors.text2)),
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
