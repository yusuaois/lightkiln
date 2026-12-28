import 'dart:async';
import 'dart:math';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../state/photos/photo_library.dart';
import '../app/blocking_dialog.dart';

/// Gets the files of [photos]. A dialog shows the progress when they have to be copied out of the photo library, which
/// takes a while, and longer when they are in iCloud. Null when the user cancels.
///
/// The files are in the order of the photos, null for one that cannot be fetched.
Future<List<String?>?> copyPhotos(BuildContext context, PhotoLibrary library, List<LibraryPhoto> photos) async {
  if (photos.every((photo) => photo.path != null)) return library.files(photos).toList();
  final progress = ValueNotifier(0.0);
  final files = <String?>[];
  final finished = Completer<List<String?>?>();
  final copying = library
      .files(photos, onProgress: (part) => progress.value = part)
      .listen(files.add, onDone: () => finished.complete(files), onError: finished.completeError, cancelOnError: true);
  final close = showBlockingDialog(
    context,
    (_) => ValueListenableBuilder(
      valueListenable: progress,
      builder: (_, part, _) => AlertDialog(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(
              value: part,
              minHeight: 4,
              color: AppColors.instrumentFill,
              backgroundColor: AppColors.hairline,
              borderRadius: BorderRadius.circular(AppRadii.small),
            ),
            const SizedBox(height: AppSpacing.lg),
            Text(tr('photosCopying', args: ['${min(photos.length, files.length + 1)}', '${photos.length}'])),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              if (!finished.isCompleted) finished.complete(null);
              unawaited(copying.cancel());
            },
            child: Text(tr('cancel')),
          ),
        ],
      ),
    ),
  );
  try {
    return await finished.future;
  } finally {
    close();
  }
}
