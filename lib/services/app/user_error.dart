import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:path/path.dart' as p;

import '../../core/models/export_errors.dart';
import '../../core/registry/display_names.dart';
import '../../native/raw_bridge.dart';
import '../../native/raw_merge.dart';
import '../hdr/hdr_merge_job.dart';
import '../hdr/raw_merge_job.dart';
import '../sr/sr_service.dart';

/// RAW 用的压缩格式解码器不支持（[RawUnsupportedCompressionException]）：参数是文件名、压缩格式的名字
const kRawUnsupportedCompressionKey = 'rawUnsupportedCompression';

/// 全图超分的内存不够（[SrInsufficientMemoryException]）：参数是「要有多少可用内存」「现在有多少」（GB）
const kSuperResNotEnoughMemoryKey = 'superResNotEnoughMemory';

/// HDR 合成的内存不够（[HdrNotEnoughMemoryException]）：参数同 [kSuperResNotEnoughMemoryKey]
const kHdrNotEnoughMemoryKey = 'hdrNotEnoughMemory';

/// 要合成的图尺寸不一样（[HdrSizeMismatchException]）
const kHdrSizeMismatchKey = 'hdrMergeSizeMismatch';

/// 要合成的图有一张打不开、解不出（[HdrDecodeException]）：参数是文件名
const kHdrDecodeFailedKey = 'hdrMergeDecodeFailed';

/// 要合成的 RAW 不是同一台相机、同样尺寸的（[RawMergeMismatchException]）
const kRawMergeMismatchKey = 'rawMergeMismatch';

/// 有一张 RAW 合不成 DNG（[RawMergeUnsupportedException]）：参数是文件名。第二个是浮点的 DNG：合成好的 HDR
const kRawMergeUnsupportedKey = 'rawMergeUnsupported', kRawMergeAlreadyHdrKey = 'rawMergeAlreadyHdr';

/// 盘上放不下（[RawMergeNotEnoughDiskException]）：参数是「要多少」「有多少」；第二个前面还有盘符
const kRawMergeDiskFullKey = 'rawMergeDiskFull', kRawMergeDriveFullKey = 'rawMergeDriveFull';

/// 合成的结果写不进去（[FileSystemException]）：参数是文件夹
const kMergeFolderUnwritableKey = 'mergeFolderUnwritable';

/// 导出的照片存过的编辑读不出来（[ExportEditsUnreadableException]）
const kExportEditsUnreadableKey = 'exportEditsUnreadable';

/// 导出用到的 LUT 找不到、读不出（[LutMissingException]）：参数是 LUT 的名字
const kExportLutMissingKey = 'exportLutMissing';

/// 给用户看的错误说明：认识的错误给翻译键和参数（说清楚是什么问题、是哪个文件），其余的原样显示
/// （`toString()`）。[path]：出错的文件，说明里要带文件名的错误用它
DisplayName userErrorMessage(Object error, {String? path}) {
  if (error is RawUnsupportedCompressionException && path != null) {
    return DisplayName.key(kRawUnsupportedCompressionKey, [_fileName(path), error.compression]);
  }
  if (error is SrInsufficientMemoryException) {
    return DisplayName.key(kSuperResNotEnoughMemoryKey, [
      _gb(error.requiredBytes + error.reserveBytes),
      _gb(error.availableBytes),
    ]);
  }
  if (mergeErrorMessage(error) case final message?) return message;
  if (error is ExportEditsUnreadableException) return const DisplayName.key(kExportEditsUnreadableKey);
  if (error is LutMissingException) return DisplayName.key(kExportLutMissingKey, [error.name]);
  return DisplayName.literal(error.toString());
}

/// 几张合成一张（[MergeJob]）做不了的原因；认不出的错误回 null
DisplayName? mergeErrorMessage(Object error) {
  switch (error) {
    case HdrNotEnoughMemoryException():
      return DisplayName.key(kHdrNotEnoughMemoryKey, [
        _gb(error.requiredBytes + error.reserveBytes),
        _gb(error.availableBytes),
      ]);
    case HdrSizeMismatchException():
      return const DisplayName.key(kHdrSizeMismatchKey);
    // 用的是不支持的压缩格式：说明是哪一张、什么格式
    case HdrDecodeException(:final path, cause: final RawUnsupportedCompressionException cause):
      return userErrorMessage(cause, path: path);
    case HdrDecodeException(:final path):
      return DisplayName.key(kHdrDecodeFailedKey, [_fileName(path)]);
    case RawMergeMismatchException():
      return const DisplayName.key(kRawMergeMismatchKey);
    case RawMergeUnsupportedException(:final kind, :final path?):
      return DisplayName.key(kind == RawMergeKind.float ? kRawMergeAlreadyHdrKey : kRawMergeUnsupportedKey, [
        _fileName(path),
      ]);
    case RawMergeNotEnoughDiskException(:final dir, :final requiredBytes, :final availableBytes):
      final drive = RegExp('^([A-Za-z]):').firstMatch(dir)?[1];
      final sizes = [_size(requiredBytes), _size(availableBytes)];
      return drive == null
          ? DisplayName.key(kRawMergeDiskFullKey, sizes)
          : DisplayName.key(kRawMergeDriveFullKey, [drive.toUpperCase(), ...sizes]);
  }
  return null;
}

String _gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);

/// 带单位，不到 1 GB 的用 MB
String _size(int bytes) => bytes < 1 << 30 ? '${bytes >> 20} MB' : '${_gb(bytes)} GB';

/// 路径里的文件名。两种分隔符都认：Windows 上选的文件带反斜杠，Android 上是正斜杠
String _fileName(String path) => p.basename(path.replaceAll('\\', '/'));

/// [userErrorMessage] 按当前语言解析成文字
String userErrorText(Object error, {String? path}) =>
    userErrorMessage(error, path: path).resolve((key, args) => tr(key, args: args));

/// [mergeErrorMessage] 按当前语言解析成文字，还认得写不进去的：读照片出的错已经包成 [HdrDecodeException]，剩下的
/// [FileSystemException] 都是写的时候出的
String? mergeErrorText(Object error) => switch (error) {
  FileSystemException(:final path?) => tr(kMergeFolderUnwritableKey, args: [p.dirname(path)]),
  _ => mergeErrorMessage(error)?.resolve((key, args) => tr(key, args: args)),
};
