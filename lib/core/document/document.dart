/// Document model v2: pure data, independent of Riverpod and dart:ui objects, usable in tests and
/// isolates.
///
/// Encoding, fingerprints and migrations are in `lib/persistence/codec_v2/` and
/// `lib/persistence/migrations/`.
library;

export '../geometry/source_info.dart';
export 'develop_params.dart';
export 'document_edits.dart';
export 'document_geometry.dart';
export 'edit_document.dart';
export 'local_adjustment.dart';
export 'mask_component.dart';
export 'node_id.dart';
export 'raw_json.dart';
export 'retouch.dart';
export 'snapshot.dart';
export 'stroke.dart';
