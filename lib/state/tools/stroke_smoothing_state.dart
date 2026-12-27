import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../stored_setting.dart';

/// Strength of the brush smoothing, 0–1, 0 = off. A setting of this device for all brushes and
/// retouch tools. Read on pointer down, so a change does not affect a running stroke.
final strokeSmoothingProvider = NotifierProvider<StoredSetting<double>, double>(
  () => StoredSetting(
    'stroke_smoothing',
    0,
    // Within 0–1 and rounded to 0.01; 0 when not finite.
    normalize: (v) => v.isFinite ? (v.clamp(0.0, 1.0) * 100).round() / 100 : 0,
  ),
);
