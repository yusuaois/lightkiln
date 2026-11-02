import 'dart:io';

import 'package:crypto/crypto.dart';

// sidecar 读写结果的公共类型：v1（`SidecarService`）和 v2（`SidecarV2Io`）共用，
// 状态层（`SidecarSyncNotifier`）按它们判断加载状态和冲突（§3.5.9）

/// 整份 sidecar 读不出来的原因
enum SidecarReadFailure {
  /// 文件存在但打不开（权限、被占用）
  unreadable,

  /// JSON 本身无法解析
  corrupt,

  /// 由更新的版本写出
  newerVersion,

  /// JSON 能解析，但已知字段的结构或类型不对
  invalidContent;

  /// 文件内容本身读不懂（损坏），用户可以放弃它重新开始。暂时读不出、由更新的
  /// 版本写出的文件可能是好的，不能放弃
  bool get canDiscard => this == corrupt || this == invalidContent;
}

/// sidecar JSON 在磁盘上的指纹：不存在，或文件字节的 sha256。
/// 写入前与读到时的指纹比较，判断文件在读之后有没有出现、被修改或被删除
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
  /// 写出的文件的指纹，下一次写入以它为准
  final SidecarFingerprint fingerprint;

  /// 原文件读不出、被改名到的位置（`.corrupt-<时间戳>`）；没有改名时为 null
  final String? quarantinedTo;
  const SidecarWritten(this.fingerprint, {this.quarantinedTo});
}

/// 全是默认值，sidecar 已删除（原来就没有时什么都没动）
class SidecarDeleted extends SidecarWriteResult {
  const SidecarDeleted();
}

/// 磁盘上的文件与调用方读到时的不一样（读之后出现、被外部修改或删除）：
/// 没有写，也没有删
class SidecarWriteConflict extends SidecarWriteResult {
  /// 磁盘上现在的指纹
  final SidecarFingerprint found;
  const SidecarWriteConflict(this.found);
}

/// 读不懂的 sidecar 已放弃：原文件改名保留，磁盘上不再有 sidecar
class SidecarDiscarded extends SidecarWriteResult {
  /// 原文件被改名到的位置（`.corrupt-<时间戳>`）
  final String movedTo;
  const SidecarDiscarded(this.movedTo);
}

/// 没有写，也没有要保存的内容（原文件读不出且请求是全默认值）
class SidecarWriteSkipped extends SidecarWriteResult {
  final String reason;
  const SidecarWriteSkipped(this.reason);
}

/// 写入失败（目录只读、磁盘满、文件被占用、原文件来自更新的版本……）
class SidecarWriteFailed extends SidecarWriteResult {
  final String message;
  final int? osErrorCode;
  const SidecarWriteFailed(this.message, {this.osErrorCode});
}

/// 文件系统错误 → 写入失败。不带 e.path：tmp 文件名是随机的，消息要稳定才能去重提示
SidecarWriteFailed sidecarWriteFailureOf(FileSystemException e) {
  final os = e.osError;
  return SidecarWriteFailed(
    os == null ? e.message : '${e.message}: ${os.message.trim()} (${os.errorCode})',
    osErrorCode: os?.errorCode,
  );
}
