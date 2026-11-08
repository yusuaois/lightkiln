/// 文档模型 v2（§3.1.4）。纯数据：不依赖 Riverpod、不持有 dart:ui 对象，可以在测试和
/// isolate 里直接用。编解码、指纹、迁移在 `lib/persistence/codec_v2/` 和
/// `lib/persistence/migrations/`。阶段 5a 只有模型和测试，没有接入 UI 和渲染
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
