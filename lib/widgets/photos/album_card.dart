import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../state/photos/photo_library.dart';
import 'photo_picture.dart';
import 'thumbnail_loader.dart';

/// All albums with their newest photo, to choose one.
class AlbumCard extends StatelessWidget {
  const AlbumCard({
    super.key,
    required this.albums,
    required this.current,
    required this.loader,
    required this.onSelected,
  });

  final List<PhotoAlbum> albums;

  /// The album shown now.
  final PhotoAlbum? current;
  final ThumbnailLoader loader;
  final ValueChanged<PhotoAlbum> onSelected;

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.surface,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(24),
      side: BorderSide(color: AppColors.subtleBorder),
    ),
    clipBehavior: Clip.antiAlias,
    child: LayoutBuilder(
      builder: (context, box) {
        final columns = box.maxWidth > 430 ? 4 : 3;
        final width = (box.maxWidth - 2 * AppSpacing.lg - AppSpacing.md * (columns - 1)) / columns;
        final text = MediaQuery.textScalerOf(context);
        return GridView.builder(
          shrinkWrap: true,
          padding: const EdgeInsets.all(AppSpacing.lg),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            crossAxisSpacing: AppSpacing.md,
            mainAxisSpacing: AppSpacing.lg,
            mainAxisExtent: width + 6 + 1.5 * (text.scale(14) + text.scale(12)),
          ),
          itemCount: albums.length,
          itemBuilder: (context, i) => _album(context, albums[i], width),
        );
      },
    ),
  );

  Widget _album(BuildContext context, PhotoAlbum album, double width) {
    final selected = album.id == current?.id;
    final accent = Theme.of(context).colorScheme.primary;
    final edge = selected ? 4.0 : 0.0;
    final size = Size.square(width - 2 * edge);
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onSelected(album),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: EdgeInsets.all(edge),
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                border: selected ? Border.all(color: accent, width: 2) : null,
              ),
              child: album.photos.isEmpty
                  ? SizedBox.fromSize(size: size)
                  : PhotoPicture(album.photos.first, size, loader: loader, radius: selected ? 12 : 16),
            ),
            const SizedBox(height: 6),
            Text(
              album.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.title.copyWith(color: selected ? accent : null),
            ),
            Text(
              MaterialLocalizations.of(context).formatDecimal(album.photos.length),
              maxLines: 1,
              style: AppTypography.value.copyWith(color: AppColors.text2, fontWeight: FontWeight.normal),
            ),
          ],
        ),
      ),
    );
  }
}
