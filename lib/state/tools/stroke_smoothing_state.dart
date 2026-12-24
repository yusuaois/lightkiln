import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 画笔的平滑有多强，0..1，0 是关（这台设备的设置，不进文档）：所有画笔和修饰工具共用一个。落笔时读，画到一半改了
/// 不影响这一笔
final strokeSmoothingProvider = NotifierProvider<StrokeSmoothingNotifier, double>(StrokeSmoothingNotifier.new);

class StrokeSmoothingNotifier extends Notifier<double> {
  static const _key = 'stroke_smoothing';
  Future<void>? _loaded;

  /// 读完之前改过：读回来的旧值不再盖上去
  bool _changed = false;

  /// 保存的偏好读完时完成（读失败也算完成，按 0）
  Future<void> get loaded => _loaded ?? Future.value();

  @override
  double build() {
    _loaded = _load();
    return 0;
  }

  /// 收到 0..1、取整到 0.01；不是有限数时是 0
  static double _clean(double v) => v.isFinite ? (v.clamp(0.0, 1.0) * 100).round() / 100 : 0;

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      if (_changed || !ref.mounted) return;
      state = _clean(p.getDouble(_key) ?? 0);
    } catch (e) {
      debugPrint('[Settings] 读取画笔的平滑失败，按 0：$e');
    }
  }

  Future<void> set(double v) async {
    _changed = true;
    final next = _clean(v);
    if (next == state) return;
    state = next;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setDouble(_key, next);
    } catch (e) {
      debugPrint('[Settings] 保存画笔的平滑失败：$e');
    }
  }
}
