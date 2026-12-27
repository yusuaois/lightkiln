import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/sr/sr_service.dart';
import '../stored_setting.dart';

/// 超分辨率预览开关（独立于 srEnabled）
class SrPreviewEnabledNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final srPreviewEnabledProvider =
    NotifierProvider<SrPreviewEnabledNotifier, bool>(
      SrPreviewEnabledNotifier.new,
    );

/// 这台设备超分有多快（[SrService.pace]）：每次超分完记下。没超分过时为 null
class SrPace extends StoredSetting<double?> {
  SrPace() : super('sr_pace', null);

  @override
  double? build() {
    final measured = SrService.instance.pace;
    void keep() => set(measured.value);
    measured.addListener(keep);
    ref.onDispose(() => measured.removeListener(keep));
    return super.build();
  }
}

final srPaceProvider = NotifierProvider<StoredSetting<double?>, double?>(SrPace.new);

/// [srPaceProvider]，没有就先量一小块。量不出来（模型没加载成、内存不够）时为 null
final srMeasuredPaceProvider = FutureProvider.autoDispose<double?>((ref) async {
  final pace = ref.watch(srPaceProvider);
  if (pace == null) await SrService.instance.measure();
  return pace;
});
