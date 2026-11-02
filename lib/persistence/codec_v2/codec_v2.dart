/// sidecar v2 的编解码（§3.1.12）：规范编码、由编解码器派生的内容指纹（`renderIrrelevant`
/// 之外的字段全部参与）、文件级编解码。阶段 5a 只有测试在用，app 仍然读写 v1
library;

export 'document_codec.dart';
export 'fingerprint.dart';
export 'sidecar_v2.dart';
