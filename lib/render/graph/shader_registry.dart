import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../brushes/brush_manifest.dart';

/// 一个 shader 资源（`pubspec.yaml` 的 `flutter: shaders:` 中的一项）
extension type const ShaderId(String asset) {
  static const develop = ShaderId('assets/shaders/develop.frag');
  static const localMask = ShaderId('assets/shaders/develop_mask.frag');
  static const sharpen = ShaderId('assets/shaders/sharpen.frag');
  static const denoise = ShaderId('assets/shaders/denoise.frag');
  static const perspective = ShaderId('assets/shaders/perspective.frag');
  static const lensCorrect = ShaderId('assets/shaders/lens_correct.frag');

  // ── 新管线（阶段 5b，`lib/render/graph/v2/`）：按名字绑定 uniform ──
  static const geometryWarp = ShaderId('assets/shaders/core/geometry_warp.frag');
  static const localApply = ShaderId('assets/shaders/core/local_apply.frag');
  static const dabCoverage = ShaderId('assets/shaders/raster/dab_coverage.frag');
  static const maskCompose = ShaderId('assets/shaders/mask/mask_compose.frag');
  static const rangeMask = ShaderId('assets/shaders/mask/range_mask.frag');
  static const retouchClone = ShaderId('assets/shaders/retouch/clone.frag');
  static const retouchHeal = ShaderId('assets/shaders/retouch/heal.frag');
  static const retouchHistory = ShaderId('assets/shaders/retouch/history.frag');

  /// 新管线的 shader（全部按名字绑定，见 `named_uniforms.dart`）
  static const v2 = {
    geometryWarp,
    localApply,
    dabCoverage,
    maskCompose,
    rangeMask,
    retouchClone,
    retouchHeal,
    retouchHistory,
  };

  /// 像素画笔 [BrushManifest.id] 对应的 shader
  static ShaderId brush(String brushId) =>
      ShaderId(brushManifests.firstWhere((m) => m.id == brushId).shaderAsset);

  /// shader 声明的 float uniform 个数（数组按元素展开，samplers 不算）
  ///
  /// 引擎的 uniform 缓冲是未初始化内存（S1），[newShader] 按这个数整块写 0；
  /// `test/architecture_test.dart` 核对它与 .frag 里的声明一致
  int get floatCount => _floatCounts[asset]!;

  /// 渲染图里所有节点可能用到的 shader：核心节点 + 全部像素画笔
  static Set<ShaderId> get all => {
    develop,
    localMask,
    sharpen,
    denoise,
    perspective,
    lensCorrect,
    for (final m in brushManifests) ShaderId(m.shaderAsset),
    ...v2,
  };
}

const _floatCounts = <String, int>{
  'assets/shaders/develop.frag': 59,
  'assets/shaders/develop_mask.frag': 24,
  'assets/shaders/sharpen.frag': 5,
  'assets/shaders/denoise.frag': 5,
  'assets/shaders/perspective.frag': 11,
  'assets/shaders/lens_correct.frag': 17,
  'assets/shaders/brushes/spot_remove.frag': 4,
  'assets/shaders/brushes/healing.frag': 4,
  'assets/shaders/brushes/spot_heal.frag': 3,
  'assets/shaders/brushes/dodge_burn.frag': 5,
  'assets/shaders/brushes/sponge.frag': 4,
  'assets/shaders/brushes/history_brush.frag': 4,
  'assets/shaders/core/geometry_warp.frag': 46,
  'assets/shaders/core/local_apply.frag': 12,
  'assets/shaders/raster/dab_coverage.frag': 136,
  'assets/shaders/mask/mask_compose.frag': 22,
  'assets/shaders/mask/range_mask.frag': 6,
  'assets/shaders/retouch/clone.frag': 14,
  'assets/shaders/retouch/heal.frag': 16,
  'assets/shaders/retouch/history.frag': 7,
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
            newShader(p);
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
