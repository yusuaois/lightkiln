import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/document/stroke.dart';

/// Defaults of the pressure options and their ranges in the UI. Minimum size and flow never reach 0
/// there: a stroke with zero pressure must stay visible.
const double kPressureGammaDefault = 0.5, kPressureMinSizeDefault = 0.2, kPressureMinFlowDefault = 0.1;
const double kPressureMinSizeFloor = 0.05, kPressureMinFlowFloor = 0.02;

/// Sensitivity slider s in [−1, 1] → γ = 4^(−s), rounded to three decimals. 0 is linear; higher
/// values need less pressure.
double pressureGammaFromSlider(double s) => (math.pow(4, -s.clamp(-1.0, 1.0)) * 1000).round() / 1000;

/// Inverse of [pressureGammaFromSlider]. Values outside the range map to the ends.
double pressureGammaToSlider(double gamma) => (-math.log(gamma.clamp(0.25, 4.0)) / math.log(4)).clamp(-1.0, 1.0);

/// How pen pressure affects a stroke. Settings of this device, shared by the local brush and the
/// retouch tools. Read on pointer down and stored in the [PressureMapping] of the stroke.
@immutable
class PressureOptions {
  /// Whether pressure controls size and flow.
  final bool size;
  final bool flow;

  /// Curve c = p^γ.
  final double gamma;

  /// Fraction of size and flow left at zero pressure.
  final double minSize;
  final double minFlow;

  const PressureOptions({
    this.size = false,
    this.flow = false,
    this.gamma = kPressureGammaDefault,
    this.minSize = kPressureMinSizeDefault,
    this.minFlow = kPressureMinFlowDefault,
  });

  /// Mapping for a stroke. [pen]: made with a stylus, since the pressure of fingers and mice means
  /// nothing. [allowFlow]: whether pressure may control the flow of this kind of stroke.
  ///
  /// [PressureMapping.none] when nothing is on. The minimum of an option that is off is not stored.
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

  /// Changed before loading finished: the stored value must not overwrite it.
  bool _changed = false;

  /// Completes when the stored value is loaded, also after a failure, which leaves the default.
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
      debugPrint('[Settings] failed to load the pressure options, using the defaults: $e');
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
      debugPrint('[Settings] failed to save the pressure options: $e');
    }
  }
}

/// Whether this device ever sent a stylus event (hover or down). The pressure options are shown
/// from then on. Independent of the hint for stylus mode.
final penSeenProvider = NotifierProvider<PenSeenNotifier, bool>(PenSeenNotifier.new);

class PenSeenNotifier extends Notifier<bool> {
  static const _key = 'pen_seen';
  Future<void>? _loaded;

  /// Completes when the stored value is loaded.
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
      debugPrint('[Settings] failed to load whether a stylus was seen, assuming not: $e');
    }
  }

  /// Records a stylus event, once.
  Future<void> mark() async {
    if (state) return;
    state = true;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_key, true);
    } catch (e) {
      debugPrint('[Settings] failed to save that a stylus was seen: $e');
    }
  }
}
