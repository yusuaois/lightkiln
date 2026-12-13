import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/document/stroke.dart';

/// 压感选项的默认值、界面上的范围。最小大小、最小流量在界面上不给 0：压力为 0 的整笔也要看得见
const double kPressureGammaDefault = 0.5, kPressureMinSizeDefault = 0.2, kPressureMinFlowDefault = 0.1;
const double kPressureMinSizeFloor = 0.05, kPressureMinFlowFloor = 0.02;

/// 灵敏度滑块的位置 s ∈ [−1, 1] → γ = 4^(−s)（留三位小数）：0 是线性，越大越「轻轻一压就到位」
double pressureGammaFromSlider(double s) => (math.pow(4, -s.clamp(-1.0, 1.0)) * 1000).round() / 1000;

/// [pressureGammaFromSlider] 的反函数；范围之外的 γ 落在两端
double pressureGammaToSlider(double gamma) => (-math.log(gamma.clamp(0.25, 4.0)) / math.log(4)).clamp(-1.0, 1.0);

/// 笔的压力怎样影响一笔（这台设备的设置，不进文档）：局部调整的画笔和修饰工具共用一套。落笔时读，写进那一笔
/// 自己的 [PressureMapping]
@immutable
class PressureOptions {
  /// 压力控制大小 / 流量
  final bool size;
  final bool flow;

  /// 曲线 c = p^γ
  final double gamma;

  /// 压力为 0 处大小 / 流量剩下的比例
  final double minSize;
  final double minFlow;

  const PressureOptions({
    this.size = false,
    this.flow = false,
    this.gamma = kPressureGammaDefault,
    this.minSize = kPressureMinSizeDefault,
    this.minFlow = kPressureMinFlowDefault,
  });

  /// 这一笔的映射。[pen]：这一笔是不是笔落下的（手指、鼠标的压力没有意义，一律不映射）；[allowFlow]：这种笔画
  /// 用不用压力控制流量。没有哪一项开着时就是 [PressureMapping.none]；关着的那一项不记它的最小值
  PressureMapping mappingFor({required bool pen, bool allowFlow = true}) {
    final f = flow && allowFlow;
    if (!pen || (!size && !f)) return PressureMapping.none;
    return PressureMapping(
      size: size,
      flow: f,
      curve: PressureMapping.gammaCurve(gamma),
      minSize: size ? minSize.clamp(0.0, 1.0).toDouble() : PressureMapping.none.minSize,
      minFlow: f ? minFlow.clamp(0.0, 1.0).toDouble() : PressureMapping.none.minFlow,
    );
  }

  PressureOptions copyWith({bool? size, bool? flow, double? gamma, double? minSize, double? minFlow}) => PressureOptions(
    size: size ?? this.size,
    flow: flow ?? this.flow,
    gamma: gamma ?? this.gamma,
    minSize: minSize ?? this.minSize,
    minFlow: minFlow ?? this.minFlow,
  );

  @override
  bool operator ==(Object other) =>
      other is PressureOptions &&
      other.size == size &&
      other.flow == flow &&
      other.gamma == gamma &&
      other.minSize == minSize &&
      other.minFlow == minFlow;

  @override
  int get hashCode => Object.hash(size, flow, gamma, minSize, minFlow);
}

final pressureOptionsProvider = NotifierProvider<PressureOptionsNotifier, PressureOptions>(PressureOptionsNotifier.new);

class PressureOptionsNotifier extends Notifier<PressureOptions> {
  static const _kSize = 'pressure_size';
  static const _kFlow = 'pressure_flow';
  static const _kGamma = 'pressure_gamma';
  static const _kMinSize = 'pressure_min_size';
  static const _kMinFlow = 'pressure_min_flow';
  Future<void>? _loaded;

  /// 读完之前改过：读回来的旧值不再盖上去
  bool _changed = false;

  /// 保存的偏好读完时完成（读失败也算完成，按默认值）
  Future<void> get loaded => _loaded ?? Future.value();

  @override
  PressureOptions build() {
    _loaded = _load();
    return const PressureOptions();
  }

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      if (_changed || !ref.mounted) return;
      const d = PressureOptions();
      double unit(String key, double fallback, double floor) {
        final v = p.getDouble(key);
        return v != null && v.isFinite ? v.clamp(floor, 1.0).toDouble() : fallback;
      }

      final g = p.getDouble(_kGamma);
      state = PressureOptions(
        size: p.getBool(_kSize) ?? d.size,
        flow: p.getBool(_kFlow) ?? d.flow,
        gamma: g != null && g.isFinite && g > 0 ? g.clamp(kPressureGammaMin, kPressureGammaMax).toDouble() : d.gamma,
        minSize: unit(_kMinSize, d.minSize, 0),
        minFlow: unit(_kMinFlow, d.minFlow, 0),
      );
    } catch (e) {
      debugPrint('[Settings] 读取压感的选项失败，按默认值：$e');
    }
  }

  Future<void> setSize(bool v) => _save(state.copyWith(size: v));
  Future<void> setFlow(bool v) => _save(state.copyWith(flow: v));
  Future<void> setGamma(double v) =>
      _save(state.copyWith(gamma: v.clamp(kPressureGammaMin, kPressureGammaMax).toDouble()));
  Future<void> setMinSize(double v) => _save(state.copyWith(minSize: v.clamp(0.0, 1.0).toDouble()));
  Future<void> setMinFlow(double v) => _save(state.copyWith(minFlow: v.clamp(0.0, 1.0).toDouble()));

  Future<void> _save(PressureOptions s) async {
    _changed = true;
    if (s == state) return;
    state = s;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_kSize, s.size);
      await p.setBool(_kFlow, s.flow);
      await p.setDouble(_kGamma, s.gamma);
      await p.setDouble(_kMinSize, s.minSize);
      await p.setDouble(_kMinFlow, s.minFlow);
    } catch (e) {
      debugPrint('[Settings] 保存压感的选项失败：$e');
    }
  }
}

/// 这台设备收到过笔的事件（悬停或落下）：压感的选项从这时起才显示。与「触控笔模式提示过没有」无关
final penSeenProvider = NotifierProvider<PenSeenNotifier, bool>(PenSeenNotifier.new);

class PenSeenNotifier extends Notifier<bool> {
  static const _key = 'pen_seen';
  Future<void>? _loaded;

  /// 保存的偏好读完时完成
  Future<void> get loaded => _loaded ?? Future.value();

  @override
  bool build() {
    _loaded = _load();
    return false;
  }

  Future<void> _load() async {
    try {
      final p = await SharedPreferences.getInstance();
      if ((p.getBool(_key) ?? false) && ref.mounted) state = true;
    } catch (e) {
      debugPrint('[Settings] 读取「收到过笔」失败，按没有：$e');
    }
  }

  /// 收到了笔的事件：记下（已经记过就不再写）
  Future<void> mark() async {
    if (state) return;
    state = true;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_key, true);
    } catch (e) {
      debugPrint('[Settings] 保存「收到过笔」失败：$e');
    }
  }
}
