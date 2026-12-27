/// Codec of v2 sidecars: canonical encoding, content fingerprints over all fields outside
/// `renderIrrelevant`, file encoding, migration from v1, and safe reads and writes.
library;

export 'document_codec.dart';
export 'fingerprint.dart';
export 'sidecar_v2.dart';
export 'sidecar_v2_io.dart';
