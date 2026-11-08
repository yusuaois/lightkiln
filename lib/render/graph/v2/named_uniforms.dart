import 'dart:ui' as ui;

import '../../../core/registry/local_params.dart';
import '../shader_registry.dart';

/// 新管线的 uniform 绑定：float / vecN / 数组按名字，sampler 按 [shaderSamplerNames] 里的**声明顺序**
///
/// sampler 不能用 dart:ui 的 `getImageSampler(name)`：它按运行时 shader 包的反射列表数下标，
/// Impeller（Vulkan）上这个列表里 sampler 的顺序不是声明顺序，而引擎绑定纹理用的是声明顺序。
/// 2304FPN6DC 上实测：clone.frag 的 uInput、history.frag 的 uSnapshot、mask_compose.frag 的 uPrev
/// 按名字查到的下标都是 1（声明在第 0 个），结果是仿制 / 历史画笔读到覆盖率图、蒙版组合的两张图对调；
/// 按声明顺序的下标绑定则读到正确的图（`test/render/v2/sampler_binding_test.dart`）。flutter_tester /
/// Skia 上两者相同，S1 ⑤ 只用了单个 sampler 的 shader，所以没有发现。float uniform 在 Vulkan 上
/// 反射成一个按声明顺序排列的结构体，按名字查是对的。
///
/// [ShaderRegistry.shader] 已把整块 float uniform 写 0（引擎的 uniform 缓冲不清零，S1）。
/// 这里再记下这次绑定写过哪些名字：每个节点的绑定函数结束前调用 [debugExpectAll]，debug 下核对
/// 「.frag 声明的每个 uniform 都设置过」（名字表由 architecture test 与 .frag 核对）。
///
/// 采样档位只允许 [ui.FilterQuality.none] / [ui.FilterQuality.low]（§3.5.10：`medium` / `high`
/// 在 Skia 和 Impeller 上语义不同，Impeller 上 `high` 让同一次渲染不可重复）
final class NamedUniforms {
  final ShaderId id;
  final ui.FragmentShader shader;
  final Set<String> _set = {};

  NamedUniforms._(this.id, this.shader);

  /// 新建 [id] 的 shader 并包一层
  factory NamedUniforms.of(ShaderRegistry registry, ShaderId id) =>
      NamedUniforms._(id, registry.shader(id));

  void float(String name, double v) {
    shader.getUniformFloat(name).set(_finite(name, v));
    _set.add(name);
  }

  void vec2(String name, double x, double y) {
    shader.getUniformVec2(name).set(_finite(name, x), _finite(name, y));
    _set.add(name);
  }

  void vec4(String name, double x, double y, double z, double w) {
    shader
        .getUniformVec4(name)
        .set(_finite(name, x), _finite(name, y), _finite(name, z), _finite(name, w));
    _set.add(name);
  }

  /// `uniform vec4 name[n]`：[values] 按 4 个 float 一组，不足的元素写 0
  void vec4Array(String name, List<double> values) {
    final arr = shader.getUniformVec4Array(name);
    assert(values.length <= arr.length * 4, '$name 只有 ${arr.length} 个元素');
    for (var i = 0; i < arr.length; i++) {
      double at(int k) => i * 4 + k < values.length ? _finite(name, values[i * 4 + k]) : 0.0;
      arr[i].set(at(0), at(1), at(2), at(3));
    }
    _set.add(name);
  }

  void sampler(
    String name,
    ui.Image image, {
    ui.FilterQuality filterQuality = ui.FilterQuality.none,
  }) {
    assert(
      filterQuality == ui.FilterQuality.none || filterQuality == ui.FilterQuality.low,
      '渲染节点只允许 none / low 采样（$name 用了 $filterQuality）',
    );
    shader.setImageSampler(samplerIndexOf(id, name), image, filterQuality: filterQuality);
    _set.add(name);
  }

  /// [name] 在 [id] 的 sampler 声明里的位置（引擎按声明顺序绑定纹理，见类说明）
  static int samplerIndexOf(ShaderId id, String name) {
    final i = shaderSamplerNames[id]?.indexOf(name) ?? -1;
    if (i < 0) throw ArgumentError('${id.asset} 没有 sampler $name');
    return i;
  }

  /// debug 下核对 [names] 都写过（每个绑定函数列出自己 shader 的全部 uniform 名）
  void debugExpectAll(Iterable<String> names) {
    assert(() {
      final missing = [for (final n in names) if (!_set.contains(n)) n];
      if (missing.isNotEmpty) {
        throw StateError('uniform 没有设置：${missing.join(', ')}');
      }
      return true;
    }());
  }

  static double _finite(String name, double v) {
    assert(v.isFinite, 'uniform $name 不是有限数：$v');
    return v.isFinite ? v : 0.0;
  }
}

/// 每个新 shader 声明的全部 uniform 名（float / vecN / 数组 / sampler）。
/// `test/architecture_test.dart` 核对它与 .frag 的声明逐一对应；各节点的绑定函数用
/// [NamedUniforms.debugExpectAll] 核对自己写满了这些名字
final Map<ShaderId, List<String>> shaderUniformNames = {
  ShaderId.geometryWarp: const [
    'uRowX', 'uRowY', 'uRowW', 'uLens', 'uK1234', 'uK5', 'uSrcFrame', 'uClampRect', //
    'uColor', 'uVig', 'uSrcTexels', 'uDebug', 'uMode', 'uTaps', 'uInput',
  ],
  ShaderId.dabCoverage: const ['uPts', 'uTip', 'uInfo'],
  ShaderId.maskCompose: const [
    'uAnalyticA', 'uAnalyticB', 'uOutput', 'uOp', 'uFinal', 'uSize', 'uPrev', 'uComp',
  ],
  ShaderId.rangeMask: const ['uRange', 'uSize', 'uImage'],
  ShaderId.localApply: [
    'uSize',
    for (final d in localParamDefs) d.uniformName,
    'uInput',
    'uCoverage',
  ],
  ShaderId.retouchClone: const [
    'uOffset', 'uCovFrame', 'uSrcLimit', 'uInSize', 'uInput', 'uCoverage',
  ],
  ShaderId.retouchHeal: const [
    'uOffset', 'uCovFrame', 'uSrcLimit', 'uInSize', 'uAux', 'uInput', 'uCoverage', 'uMembrane', //
    'uSourceLow',
  ],
  ShaderId.retouchHistory: const ['uCovFrame', 'uSize', 'uOpacity', 'uSnapshot', 'uCoverage'],
};

/// 每个新 shader 的 sampler，按 .frag 里的**声明顺序**：下标就是 `setImageSampler` 的下标
/// （见 [NamedUniforms] 的说明）。`test/architecture_test.dart` 核对它与 .frag 的声明顺序相同
const Map<ShaderId, List<String>> shaderSamplerNames = {
  ShaderId.geometryWarp: ['uInput'],
  ShaderId.dabCoverage: [],
  ShaderId.maskCompose: ['uPrev', 'uComp'],
  ShaderId.rangeMask: ['uImage'],
  ShaderId.localApply: ['uInput', 'uCoverage'],
  ShaderId.retouchClone: ['uInput', 'uCoverage'],
  ShaderId.retouchHeal: ['uInput', 'uCoverage', 'uMembrane', 'uSourceLow'],
  ShaderId.retouchHistory: ['uSnapshot', 'uCoverage'],
};
