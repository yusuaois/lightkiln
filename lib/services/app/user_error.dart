import 'package:easy_localization/easy_localization.dart';
import 'package:path/path.dart' as p;

import '../../core/models/export_errors.dart';
import '../../core/registry/display_names.dart';
import '../../native/raw_bridge.dart';
import '../hdr/hdr_merge_job.dart';
import '../sr/sr_service.dart';

/// RAW 用的压缩格式解码器不支持（[RawUnsupportedCompressionException]）：参数是文件名、压缩格式的名字
const kRawUnsupportedCompressionKey = 'rawUnsupportedCompression';

/// 全图超分的内存不够（[SrInsufficientMemoryException]）：参数是「要有多少可用内存」「现在有多少」（GB）
const kSuperResNotEnoughMemoryKey = 'superResNotEnoughMemory';

/// HDR 合成的内存不够（[HdrNotEnoughMemoryException]）：参数同 [kSuperResNotEnoughMemoryKey]
const kHdrNotEnoughMemoryKey = 'hdrNotEnoughMemory';

/// 要合成的图尺寸不一样（[HdrSizeMismatchException]）
const kHdrSizeMismatchKey = 'hdrMergeSizeMismatch';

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
  String gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);
  if (error is SrInsufficientMemoryException) {
    return DisplayName.key(kSuperResNotEnoughMemoryKey, [
      gb(error.requiredBytes + error.reserveBytes),
      gb(error.availableBytes),
    ]);
  }
  if (error is HdrNotEnoughMemoryException) {
    return DisplayName.key(kHdrNotEnoughMemoryKey, [
      gb(error.requiredBytes + error.reserveBytes),
      gb(error.availableBytes),
    ]);
  }
  if (error is HdrSizeMismatchException) return const DisplayName.key(kHdrSizeMismatchKey);
  if (error is ExportEditsUnreadableException) return const DisplayName.key(kExportEditsUnreadableKey);
  if (error is LutMissingException) return DisplayName.key(kExportLutMissingKey, [error.name]);
  return DisplayName.literal(error.toString());
}

/// 路径里的文件名。两种分隔符都认：Windows 上选的文件带反斜杠，Android 上是正斜杠
String _fileName(String path) => p.basename(path.replaceAll('\\', '/'));

/// [userErrorMessage] 按当前语言解析成文字
String userErrorText(Object error, {String? path}) =>
    userErrorMessage(error, path: path).resolve((key, args) => tr(key, args: args));
