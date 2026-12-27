import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../stored_setting.dart';

/// 画笔的平滑有多强，0..1，0 是关（这台设备的设置，不进文档）：所有画笔和修饰工具共用一个。落笔时读，画到一半改了
/// 不影响这一笔
final strokeSmoothingProvider = NotifierProvider<StoredSetting<double>, double>(
  () => StoredSetting(
    'stroke_smoothing',
    0,
    // 收到 0..1、取整到 0.01；不是有限数时是 0
    normalize: (v) => v.isFinite ? (v.clamp(0.0, 1.0) * 100).round() / 100 : 0,
  ),
);
