import 'package:easy_localization/easy_localization.dart';

import '../../core/registry/display_names.dart';
import '../sr/sr_service.dart';

/// 全图超分的内存不够（[SrInsufficientMemoryException]）：参数是「要有多少可用内存」「现在有多少」（GB）
const kSuperResNotEnoughMemoryKey = 'superResNotEnoughMemory';

/// 给用户看的错误说明：认识的错误给翻译键和参数（说清楚是什么问题、是哪个文件），其余的原样显示
/// （`toString()`）。[path]：出错的文件，说明里要带文件名的错误用它
DisplayName userErrorMessage(Object error, {String? path}) {
  if (error is SrInsufficientMemoryException) {
    String gb(int bytes) => (bytes / (1 << 30)).toStringAsFixed(1);
    return DisplayName.key(kSuperResNotEnoughMemoryKey, [
      gb(error.requiredBytes + error.reserveBytes),
      gb(error.availableBytes),
    ]);
  }
  return DisplayName.literal(error.toString());
}

/// [userErrorMessage] 按当前语言解析成文字
String userErrorText(Object error, {String? path}) =>
    userErrorMessage(error, path: path).resolve((key, args) => tr(key, args: args));
