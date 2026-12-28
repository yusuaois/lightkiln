import 'dart:io';

import 'package:onnxruntime_v2/onnxruntime_v2.dart';

/// Lets a model run on the best hardware that ONNX Runtime finds, on iOS on the CPU: Core ML hasn't been tried on a
/// device.
void addProviders(OrtSessionOptions options) {
  if (Platform.isIOS) {
    options.appendCPUProvider(CPUFlags.useArena);
  } else {
    options.appendDefaultProviders();
  }
}
