import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/crop_params.dart';
import '../../core/models/crop_ratio.dart';
import '../../core/models/v1_document_interop.dart';
import '../providers.dart';

/// Whether the crop editor is open. The draft belongs to one photo, so switching photos closes it
/// like cancel.
class CropEditModeNotifier extends Notifier<bool> {
  @override
  bool build() {
    ref.listen<String?>(activeShotPathProvider, (prev, next) {
      if (prev != next) state = false;
    });
    return false;
  }

  void set(bool v) => state = v;
}

final cropEditModeProvider = NotifierProvider<CropEditModeNotifier, bool>(
  CropEditModeNotifier.new,
);

/// The draft of the crop editor. Starts with orientation and crop of the document; a commit writes
/// it back as one undoable edit.
class CropDraftNotifier extends Notifier<CropParams> {
  @override
  CropParams build() => CropParams.identity;

  void reset(CropParams initial) => state = initial;
  void update(CropParams next) => state = next;
}

final cropDraftProvider = NotifierProvider<CropDraftNotifier, CropParams>(
  CropDraftNotifier.new,
);

/// Locked aspect ratio of the crop, set together with the draft by [enterCropMode].
class CropAspectNotifier extends Notifier<CropAspect> {
  @override
  CropAspect build() => CropAspect.free;

  void set(CropAspect v) => state = v;
}

final cropAspectProvider = NotifierProvider<CropAspectNotifier, CropAspect>(CropAspectNotifier.new);

/// Opens the crop editor with orientation and crop of the document as draft.
void enterCropMode(WidgetRef ref) {
  final doc = ref.read(documentProvider).doc;
  if (doc == null || !ref.read(documentProvider.notifier).canEdit) return;
  final crop = doc.geometry.cropParams;
  ref.read(cropDraftProvider.notifier).reset(crop);
  ref
      .read(cropAspectProvider.notifier)
      .set(CropAspect.recognize(crop, crop.photoAspectFor(doc.source.width, doc.source.height)));
  ref.read(cropEditModeProvider.notifier).set(true);
}

/// Writes the draft to the document as one undoable edit and closes the editor.
///
/// Does nothing when already closed: after switching photos the panel is still on screen for a
/// frame, and the draft belongs to the previous photo.
void commitCrop(WidgetRef ref) {
  if (!ref.read(cropEditModeProvider)) return;
  final draft = ref.read(cropDraftProvider);
  final doc = ref.read(documentProvider).doc;
  if (doc != null && doc.geometry.cropParams != draft) {
    ref.read(documentProvider.notifier).apply(
      (d) => d.copyWith(geometry: d.geometry.withCropParams(draft)),
      labelKeys: const ['crop'],
    );
  }
  ref.read(cropEditModeProvider.notifier).set(false);
}

/// Closes the editor without a change.
void cancelCrop(WidgetRef ref) {
  ref.read(cropEditModeProvider.notifier).set(false);
}
