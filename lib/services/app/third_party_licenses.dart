// 随应用发布、又不是 Dart 包的第三方组件：原生库、模型、数据。它们的许可和 Dart 包的一起列在许可页里
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const thirdPartyLicensesDir = 'assets/licenses/';

/// 许可原文（[thirdPartyLicensesDir] 里的文件）→ 用它的组件。同一个组件的几份按这里的次序显示
const thirdPartyLicenses = <String, List<String>>{
  'libraw.txt': ['LibRaw'],
  'libgphoto2.txt': ['libgphoto2'],
  'libusb.txt': ['libusb'],
  'libltdl.txt': ['libltdl'],
  'lgpl-2.1.txt': ['LibRaw', 'libgphoto2', 'libusb', 'libltdl'],
  'lgpl-3.0.txt': ['libgphoto2'],
  'mingw-w64.txt': ['MinGW-w64 runtime'],
  'gcc-runtime.txt': ['GCC runtime libraries'],
  'libdeflate.txt': ['libdeflate'],
  'libjxl.txt': ['libjxl'],
  'highway.txt': ['Highway'],
  'onnxruntime.txt': ['ONNX Runtime'],
  'lensfun-db.txt': ['Lensfun database'],
  'realesrgan.txt': ['Real-ESRGAN'],
  'edgesam.txt': ['EdgeSAM'],
  'film-presets.txt': ['Film presets'],
};

/// 登记一次；原文在打开许可页时才读。Windows 上检出的是 CRLF，`LicenseEntryWithLineBreaks` 只认 LF
void registerThirdPartyLicenses() => LicenseRegistry.addLicense(() async* {
  for (final MapEntry(key: file, value: names) in thirdPartyLicenses.entries) {
    final text = await rootBundle.loadString('$thirdPartyLicensesDir$file', cache: false);
    yield LicenseEntryWithLineBreaks(names, text.replaceAll('\r\n', '\n'));
  }
});
