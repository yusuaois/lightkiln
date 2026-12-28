import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../state/photos/photo_library.dart';
import 'photo_picture.dart';
import 'thumbnail_loader.dart';

/// The chosen photos, with the button that imports them.
class PhotoTray extends StatelessWidget {
  const PhotoTray({
    super.key,
    required this.photos,
    required this.loader,
    required this.onClear,
    required this.onImport,
  });

  final Iterable<LibraryPhoto> photos;
  final ThumbnailLoader loader;
  final VoidCallback onClear, onImport;

  @override
  Widget build(BuildContext context) {
    const size = 44.0, step = 32.0;
    final count = photos.length;
    return Container(
      height: 64,
      padding: const EdgeInsets.only(left: AppSpacing.xs, right: 10),
      decoration: BoxDecoration(
        color: AppColors.raised,
        borderRadius: BorderRadius.circular(32),
        border: Border.all(color: AppColors.faintBorder),
        boxShadow: const [BoxShadow(color: Color(0x99000000), blurRadius: 24, offset: Offset(0, 8))],
      ),
      child: Row(
        children: [
          IconButton(
            onPressed: onClear,
            tooltip: tr('selectNone'),
            icon: const Icon(Icons.close, size: 20, color: AppColors.text2),
          ),
          Expanded(
            child: SizedBox(
              height: size,
              child: LayoutBuilder(
                builder: (_, box) {
                  final fit = math.min(4, ((box.maxWidth - size) / step).floor() + 1);
                  return Stack(
                    children: [
                      // The last ones, so that a new choice is seen.
                      for (final (i, photo) in photos.skip(math.max(0, count - fit)).indexed)
                        Positioned(
                          key: ValueKey(photo.id),
                          left: i * step,
                          child: DecoratedBox(
                            position: DecorationPosition.foreground,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: AppColors.raised, width: 2),
                            ),
                            child: PhotoPicture(photo, const Size.square(size), loader: loader, radius: 10),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 44),
              padding: const EdgeInsets.symmetric(horizontal: 22),
            ),
            onPressed: onImport,
            child: Text(tr('folderImportConfirm', args: ['$count']), style: AppTypography.title),
          ),
        ],
      ),
    );
  }
}
