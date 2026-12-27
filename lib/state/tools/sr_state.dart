import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/sr/sr_service.dart';
import '../stored_setting.dart';

/// Preview of super-resolution, independent of srEnabled.
class SrPreviewEnabledNotifier extends Notifier<bool> {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

final srPreviewEnabledProvider =
    NotifierProvider<SrPreviewEnabledNotifier, bool>(
      SrPreviewEnabledNotifier.new,
    );

/// Speed of super-resolution on this device ([SrService.pace]), recorded after each run. Null
/// before the first.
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

/// [srPaceProvider], or measured with a small tile when there is none. Null when that fails (model
/// not loaded, too little memory).
final srMeasuredPaceProvider = FutureProvider.autoDispose<double?>((ref) async {
  final pace = ref.watch(srPaceProvider);
  if (pace == null) await SrService.instance.measure();
  return pace;
});
