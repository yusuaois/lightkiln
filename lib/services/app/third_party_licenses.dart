// Third-party components shipped with the app that are not Dart packages: native libraries, models,
// data. The license page lists them together with the Dart packages.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

const thirdPartyLicensesDir = 'assets/licenses/';

/// License text (file in [thirdPartyLicensesDir]) → components that use it. Several texts of one
/// component are shown in this order.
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

/// Registers the licenses once. The texts are read when the license page opens. Files checked out
/// on Windows have CRLF line breaks, and `LicenseEntryWithLineBreaks` only knows LF.
void registerThirdPartyLicenses() => LicenseRegistry.addLicense(() async* {
  for (final MapEntry(key: file, value: names) in thirdPartyLicenses.entries) {
    final text = await rootBundle.loadString('$thirdPartyLicensesDir$file', cache: false);
    yield LicenseEntryWithLineBreaks(names, text.replaceAll('\r\n', '\n'));
  }
});
