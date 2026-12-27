import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';

/// Source image of the photo in the preview ([DecodedImageState.uiImage]), used by the base.
///
/// Null while it is loading or when the image state belongs to another file. Does not own the
/// image.
final previewSourceProvider = Provider<ui.Image?>((ref) {
  final st = ref.watch(imageNotifierProvider).value;
  final activePath = ref.watch(activeFilePathProvider);
  if (st == null || st.path != activePath) return null;
  return st.uiImage;
});

/// Source of tiles finer than the base: [DecodedImageState.uiImage] when full size can be rendered,
/// else null.
///
/// Standard images are always full size. For RAW the full-size pixels are in memory, attached to
/// `uiImage`, and rendering uploads the parts it needs. They are missing after a load from the
/// decode cache until the photo is decoded again. Does not own the image.
class HiResSourceNotifier extends Notifier<ui.Image?> {
  @override
  ui.Image? build() {
    final st = ref.watch(imageNotifierProvider).value;
    final activePath = ref.watch(activeFilePathProvider);
    if (st == null || st.path != activePath || !st.hasFullSource) return null;
    return st.uiImage;
  }
}

final hiResSourceProvider = NotifierProvider<HiResSourceNotifier, ui.Image?>(
  HiResSourceNotifier.new,
);
