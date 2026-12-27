import 'dart:io';

import 'package:crypto/crypto.dart';

// Result types of reading and writing sidecars, shared by v1 (`SidecarService`) and v2
// (`SidecarV2Io`). `SidecarSyncNotifier` derives load states and conflicts from them.

/// Why a sidecar cannot be read.
enum SidecarReadFailure {
  /// The file exists but cannot be opened: no permission, or in use.
  unreadable,

  /// The JSON cannot be parsed.
  corrupt,

  /// Written by a newer version.
  newerVersion,

  /// The JSON is valid, but a known field has the wrong structure or type.
  invalidContent;

  /// Whether the user may discard the file and start over, because its content is damaged.
  ///
  /// Files that cannot be read now or come from a newer version may be fine and cannot be
  /// discarded.
  bool get canDiscard => this == corrupt || this == invalidContent;
}

/// Fingerprint of the sidecar on disk: absent, or the sha256 of its bytes.
///
/// Compared before a write to detect files that appeared, changed or vanished since they were read.
extension type const SidecarFingerprint._(String _sha256) {
  static const absent = SidecarFingerprint._('');

  SidecarFingerprint.ofBytes(List<int> bytes)
    : _sha256 = sha256.convert(bytes).toString();

  bool get isAbsent => _sha256.isEmpty;
}

sealed class SidecarWriteResult {
  const SidecarWriteResult();
}

class SidecarWritten extends SidecarWriteResult {
  /// Fingerprint of the written file, expected by the next write.
  final SidecarFingerprint fingerprint;

  /// New name of the unreadable original (`.corrupt-<timestamp>`), null when nothing was renamed.
  final String? quarantinedTo;
  const SidecarWritten(this.fingerprint, {this.quarantinedTo});
}

/// There was nothing to save: the sidecar was deleted, if there was one.
class SidecarDeleted extends SidecarWriteResult {
  const SidecarDeleted();
}

/// The file on disk is not the one the caller read. Nothing was written or deleted.
class SidecarWriteConflict extends SidecarWriteResult {
  /// Fingerprint of the file now on disk.
  final SidecarFingerprint found;
  const SidecarWriteConflict(this.found);
}

/// The unreadable sidecar was discarded: renamed, so that there is no sidecar any more.
class SidecarDiscarded extends SidecarWriteResult {
  /// New name of the original (`.corrupt-<timestamp>`).
  final String movedTo;
  const SidecarDiscarded(this.movedTo);
}

/// Nothing was written and there was nothing to save: the file is unreadable and the edits are
/// defaults.
class SidecarWriteSkipped extends SidecarWriteResult {
  final String reason;
  const SidecarWriteSkipped(this.reason);
}

/// The write failed: read-only folder, full disk, file in use, file of a newer version.
class SidecarWriteFailed extends SidecarWriteResult {
  final String message;
  final int? osErrorCode;
  const SidecarWriteFailed(this.message, {this.osErrorCode});
}

/// Converts a file system error to a failed write.
///
/// Leaves out e.path: names of temporary files are random, and repeated messages must be equal to
/// be shown once.
SidecarWriteFailed sidecarWriteFailureOf(FileSystemException e) {
  final os = e.osError;
  return SidecarWriteFailed(
    os == null ? e.message : '${e.message}: ${os.message.trim()} (${os.errorCode})',
    osErrorCode: os?.errorCode,
  );
}
