import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// 一个 shader 资源（`pubspec.yaml` 的 `flutter: shaders:` 中的一项）
extension type const ShaderId(String asset) {
  static const develop = ShaderId('assets/shaders/develop.frag');
  static const sharpen = ShaderId('assets/shaders/sharpen.frag');
  static const sharpenBlur = ShaderId('assets/shaders/sharpen_blur.frag');
  static const denoise = ShaderId('assets/shaders/denoise.frag');
  static const denoiseChromaDown = ShaderId('assets/shaders/denoise_chroma_down.frag');
  static const denoiseChroma = ShaderId('assets/shaders/denoise_chroma.frag');
  static const geometryWarp = ShaderId('assets/shaders/core/geometry_warp.frag');
  static const pyramidDown = ShaderId('assets/shaders/core/pyramid_down.frag');
  static const scaleLevel = ShaderId('assets/shaders/core/scale_level.frag');
  static const localApply = ShaderId('assets/shaders/core/local_apply.frag');
  static const historyApply = ShaderId('assets/shaders/core/history_apply.frag');
  static const dabCoverage = ShaderId('assets/shaders/raster/dab_coverage.frag');
  static const maskCompose = ShaderId('assets/shaders/mask/mask_compose.frag');
  static const edgeRefineCoeff = ShaderId('assets/shaders/mask/edge_refine_coeff.frag');
  static const edgeRefineMean = ShaderId('assets/shaders/mask/edge_refine_mean.frag');
  static const edgeRefineApply = ShaderId('assets/shaders/mask/edge_refine_apply.frag');
  static const retouchClone = ShaderId('assets/shaders/retouch/clone.frag');
  static const retouchHeal = ShaderId('assets/shaders/retouch/heal.frag');
  static const retouchHistory = ShaderId('assets/shaders/retouch/history.frag');

  /// 渲染图的全部 shader，全部按名字绑定（`named_uniforms.dart` 的 `shaderUniformNames` /
  /// `shaderSamplerNames`）。develop / denoise / sharpen 原来按下标绑定，shader 审计 S3 改成按名字
  static const v2 = {
    develop,
    sharpen,
    sharpenBlur,
    denoise,
    denoiseChromaDown,
    denoiseChroma,
    pyramidDown,
    scaleLevel,
    geometryWarp,
    localApply,
    historyApply,
    dabCoverage,
    maskCompose,
    edgeRefineCoeff,
    edgeRefineMean,
    edgeRefineApply,
    retouchClone,
    retouchHeal,
    retouchHistory,
  };

  /// shader 声明的 float uniform 个数（数组按元素展开，samplers 不算）
  ///
  /// 引擎的 uniform 缓冲是未初始化内存（S1），[newShader] 按这个数整块写 0；
  /// `test/architecture_test.dart` 核对它与 .frag 里的声明一致
  int get floatCount => _floatCounts[asset]!;

  /// 渲染图里所有节点可能用到的 shader
  static Set<ShaderId> get all => v2;
}

const _floatCounts = <String, int>{
  'assets/shaders/develop.frag': 188,
  'assets/shaders/sharpen.frag': 30,
  'assets/shaders/sharpen_blur.frag': 21,
  'assets/shaders/denoise.frag': 37,
  'assets/shaders/denoise_chroma_down.frag': 9,
  'assets/shaders/denoise_chroma.frag': 28,
  'assets/shaders/core/geometry_warp.frag': 58,
  'assets/shaders/core/pyramid_down.frag': 13,
  'assets/shaders/core/scale_level.frag': 8,
  'assets/shaders/core/local_apply.frag': 373,
  'assets/shaders/core/history_apply.frag': 238,
  'assets/shaders/raster/dab_coverage.frag': 1360,
  'assets/shaders/mask/mask_compose.frag': 234,
  'assets/shaders/mask/edge_refine_coeff.frag': 16,
  'assets/shaders/mask/edge_refine_mean.frag': 8,
  'assets/shaders/mask/edge_refine_apply.frag': 24,
  'assets/shaders/retouch/clone.frag': 20,
  'assets/shaders/retouch/heal.frag': 22,
  'assets/shaders/retouch/history.frag': 9,
};

/// 注册表里每个 program 对应的 float uniform 个数
final _programFloatCount = Expando<int>('floatCount');

/// 从注册表里的 [program] 新建一个 shader，并把全部 float uniform 写 0
///
/// 引擎用未初始化内存做 uniform 缓冲（S1）：没写到的 uniform 不保证是 0。
/// debug 下核对声明的个数与 program 实际的个数一致
ui.FragmentShader newShader(ui.FragmentProgram program) {
  final shader = program.fragmentShader();
  final count = _programFloatCount[program];
  assert(count != null, 'FragmentProgram 必须来自 ShaderRegistry');
  if (count == null) return shader;
  for (var i = 0; i < count; i++) {
    shader.setFloat(i, 0);
  }
  assert(_hasExactFloatCount(shader, count), 'uniform 个数不是 $count');
  return shader;
}

bool _hasExactFloatCount(ui.FragmentShader shader, int count) {
  try {
    shader.setFloat(count, 0);
    return false;
  } on RangeError {
    return true;
  }
}

/// 渲染图需要的 shader 没有加载成功：渲染整体失败，不跳过任何 pass
class ShaderNotReady implements Exception {
  final List<ShaderId> missing;
  const ShaderNotReady(this.missing);

  @override
  String toString() =>
      'ShaderNotReady: ${missing.map((s) => s.asset).join(', ')}';
}

/// 必需的 shader 注册表：取不到的 program 一律抛 [ShaderNotReady]，绝不返回 null
///
/// 某个 shader 加载失败时，只有用到它的渲染失败（执行器开始前检查），其余照常
@immutable
class ShaderRegistry {
  final Map<ShaderId, ui.FragmentProgram> _programs;

  /// 加载失败的 shader 及原因
  final Map<ShaderId, Object> failures;

  const ShaderRegistry._(this._programs, this.failures);

  /// 测试用：直接用已加载的 program 构建
  ShaderRegistry.of(Map<ShaderId, ui.FragmentProgram> programs)
    : _programs = Map.unmodifiable(programs),
      failures = const {} {
    programs.forEach((id, p) => _programFloatCount[p] = id.floatCount);
  }

  /// 并行加载 [all]，并各创建一次 [ui.FragmentShader]（CPU 侧编译，不碰 GPU）
  static Future<ShaderRegistry> load(Set<ShaderId> all) async {
    final programs = <ShaderId, ui.FragmentProgram>{};
    final failures = <ShaderId, Object>{};
    await Future.wait(
      all.map(
        (id) => ui.FragmentProgram.fromAsset(id.asset).then(
          (p) {
            _programFloatCount[p] = id.floatCount;
            newShader(p).dispose();
            programs[id] = p;
          },
          onError: (Object e) {
            debugPrint('[ShaderRegistry] ${id.asset} failed to load: $e');
            failures[id] = e;
          },
        ),
      ),
    );
    return ShaderRegistry._(Map.unmodifiable(programs), Map.unmodifiable(failures));
  }

  bool has(ShaderId id) => _programs.containsKey(id);

  /// [id] 的新 shader（uniform 已整块写 0）；没有加载时抛 [ShaderNotReady]
  ui.FragmentShader shader(ShaderId id) => newShader(this[id]);

  ui.FragmentProgram operator [](ShaderId id) {
    final p = _programs[id];
    if (p == null) throw ShaderNotReady([id]);
    return p;
  }

  /// [ids] 中缺失的 shader；为空表示都已就绪
  List<ShaderId> missing(Iterable<ShaderId> ids) =>
      [for (final id in ids) if (!_programs.containsKey(id)) id];

  /// 去掉若干 program 的副本（负向测试用）
  ShaderRegistry without(Set<ShaderId> ids) => ShaderRegistry._(
    Map.unmodifiable({
      for (final e in _programs.entries)
        if (!ids.contains(e.key)) e.key: e.value,
    }),
    failures,
  );
}
