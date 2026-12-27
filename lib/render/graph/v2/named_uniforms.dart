import 'dart:ui' as ui;

import '../../../core/registry/local_params.dart';
import '../shader_registry.dart';

/// 渲染图的 uniform 绑定（全部 shader）：float / vecN / 数组按名字，sampler 按 [shaderSamplerNames] 里的**声明顺序**
///
/// sampler 不能用 dart:ui 的 `getImageSampler(name)`：它按运行时 shader 包的反射列表数下标，
/// Impeller（Vulkan）上这个列表里 sampler 的顺序不是声明顺序，而引擎绑定纹理用的是声明顺序。
/// 2304FPN6DC 上实测：clone.frag 的 uInput、history.frag 的 uSnapshot、mask_compose.frag 的 uPrev（6i 之前的写法）
/// 按名字查到的下标都是 1（声明在第 0 个），结果是仿制 / 历史画笔读到覆盖率图、蒙版组合的两张图对调；
/// 按声明顺序的下标绑定则读到正确的图（`test/render/v2/sampler_binding_test.dart`）。flutter_tester /
/// Skia 上两者相同，S1 ⑤ 只用了单个 sampler 的 shader，所以没有发现。float uniform 在 Vulkan 上
/// 反射成一个按声明顺序排列的结构体，按名字查是对的。
///
/// float 的偏移按名字查一次（`getUniformFloat(name).shaderIndex`）后按 shader 缓存，之后直接
/// `setFloat`。不在每次绑定时调 `getUniformFloat` / `getUniformVec4Array`：dart:ui 每次都新建槽位
/// 对象并登记 WeakReference，`getUniformVec4Array` 还给每个元素建整个数组那么多的槽位（`uPts[32]`
/// 一次 4096 个）。阶段 5b 的光栅化器每块调一次，N = 500 时每块约 1.5 ms 的 CPU 时间，是「局部画笔
/// 多时每笔的固定开销」的主要来源（§3.5.13 第 7 条，Windows profile 实测）。
///
/// [ShaderRegistry.shader] 已把整块 float uniform 写 0（引擎的 uniform 缓冲不清零，S1）。
/// 这里再记下这次绑定写过哪些名字：每个节点的绑定函数结束前调用 [debugExpectAll]，debug 下核对
/// 「.frag 声明的每个 uniform 都设置过」（名字表由 architecture test 与 .frag 核对）。
///
/// 采样档位只允许 [ui.FilterQuality.none] / [ui.FilterQuality.low]（§3.5.10：`medium` / `high`
/// 在 Skia 和 Impeller 上语义不同，Impeller 上 `high` 让同一次渲染不可重复）
final class NamedUniforms {
  final ShaderId id;

  /// [id] 的宽版（输入和结果是宽图，`core/wide.frag`）：uniform 与普通版相同
  final bool wide;
  final ui.FragmentShader shader;
  final Set<String> _set = {};

  NamedUniforms._(this.id, this.wide, this.shader);

  /// 新建 [id]（[wide]：它的宽版）的 shader 并包一层。用完（最后一次 draw 录进画布之后）必须 [dispose]
  factory NamedUniforms.of(ShaderRegistry registry, ShaderId id, {bool wide = false}) {
    assert(() {
      debugLiveCount++;
      return true;
    }());
    return NamedUniforms._(id, wide, registry.shader(id, wide: wide));
  }

  /// 还没 [dispose] 的个数（只在 debug 下计数）。一次渲染结束后应当回到渲染前的值
  /// （`raster_api_equivalence_test.dart`）
  static int debugLiveCount = 0;

  /// 释放 shader。draw 录进画布时引擎已经复制了 uniform 和 sampler（S1 ④），之后不再需要 shader 对象。
  ///
  /// 必须调用：`FragmentShader` 一直引用着绑定给它的图，图 dispose 了、shader 还在，纹理就不释放；
  /// 不显式释放的话要等 Dart GC（S10：120 个 1024² 的 pass，shader 都活着时多占 480 MB）
  void dispose() {
    shader.dispose();
    assert(() {
      debugLiveCount--;
      return true;
    }());
  }

  /// (shader, 名字) → float 偏移与个数。同一个 ShaderId 的所有 FragmentShader 布局相同
  static final Map<ShaderId, Map<String, ({int offset, int size})>> _layout = {};

  /// [name] 的第一个 float 的偏移；[vec4Array] 时 size 是整个数组的 float 数（只在第一次查）
  ({int offset, int size}) _slot(String name, {bool vec4Array = false}) {
    final byName = _layout.putIfAbsent(id, () => {});
    return byName[name] ??= (
      offset: shader.getUniformFloat(name).shaderIndex,
      size: vec4Array ? shader.getUniformVec4Array(name).length * 4 : 0,
    );
  }

  void float(String name, double v) {
    shader.setFloat(_slot(name).offset, _finite(name, v));
    _set.add(name);
  }

  void vec2(String name, double x, double y) {
    final o = _slot(name).offset;
    shader
      ..setFloat(o, _finite(name, x))
      ..setFloat(o + 1, _finite(name, y));
    _set.add(name);
  }

  void vec4(String name, double x, double y, double z, double w) {
    final o = _slot(name).offset;
    shader
      ..setFloat(o, _finite(name, x))
      ..setFloat(o + 1, _finite(name, y))
      ..setFloat(o + 2, _finite(name, z))
      ..setFloat(o + 3, _finite(name, w));
    _set.add(name);
  }

  /// 每个 vec4 数组上一次写了多少个 float：下一次只把「上次写过、这次没写到」的那一段清零
  final Map<String, int> _arrayWritten = {};

  /// `uniform vec4 name[n]`：[values] 按 4 个 float 一组，不足的元素是 0。
  ///
  /// 新建的 shader 整块是 0（[ShaderRegistry.shader]），所以只需要清掉上一次写过的部分：大数组
  /// （`dab_coverage.frag` 的 `uPts[256]`）每次 draw 只写用到的那一段
  void vec4Array(String name, List<double> values) {
    final s = _slot(name, vec4Array: true);
    assert(values.length <= s.size, '$name 只有 ${s.size ~/ 4} 个元素');
    final n = values.length;
    for (var i = 0; i < n; i++) {
      shader.setFloat(s.offset + i, _finite(name, values[i]));
    }
    final before = _arrayWritten[name] ?? 0;
    for (var i = n; i < before; i++) {
      shader.setFloat(s.offset + i, 0.0);
    }
    _arrayWritten[name] = n;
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

/// 每个 shader 声明的全部 uniform 名（float / vecN / 数组 / sampler）。
/// `test/architecture_test.dart` 核对它与 .frag 的声明逐一对应；各节点的绑定函数用
/// [NamedUniforms.debugExpectAll] 核对自己写满了这些名字
final Map<ShaderId, List<String>> shaderUniformNames = {
  ShaderId.develop: const [
    'uSize', 'uExposure', 'uTempScale', 'uTint', 'uSaturation', 'uVibrance', 'uTone', 'uToneInfo', //
    'uHueROYG', 'uHueCBPM', 'uSatROYG', 'uSatCBPM',
    'uLumROYG', 'uLumCBPM', 'uLutIntensity', 'uLutSize', 'uHasLut', 'uLutIntensityB', 'uLutSizeB',
    'uHasLutB', 'uHasCurve', 'uGrainAmount', 'uGrainSize', 'uGrainShadowThr', 'uGrainHighlightThr',
    'uGrainShadowStr', 'uGrainHighlightStr', 'uGrainShadowSize', 'uGrainHighlightSize',
    'uGrainRedRatio', 'uGrainBlueRatio', 'uGrainCorrelation', 'uGrainColorPreserve',
    'uGrainOriginX', 'uGrainOriginY', 'uGrainLodScale', 'uGrainRefHeight', 'uDither', //
    'uImage', 'uLut', 'uLutB', 'uCurve',
  ],
  ShaderId.denoise: const [
    'uInRect', 'uValidRect', 'uLumaKernel', 'uLumaTaps', 'uLumaInv2s2', 'uLuma', 'uChromaRect', 'uLowSize', //
    'uFactor', 'uGuide', 'uColor', 'uDither', 'uImage', 'uChroma',
  ],
  ShaderId.denoiseChromaDown: const ['uInRect', 'uValidRect', 'uFactor', 'uImage'],
  ShaderId.pyramidDown: const ['uInRect', 'uValidRect', 'uLinear', 'uDither', 'uImage'],
  ShaderId.scaleLevel: const ['uInRect', 'uSizes', 'uImage'],
  ShaderId.narrow: const ['uSize', 'uImage'],
  ShaderId.wideMix: const ['uSize', 'uOpacity', 'uUnder', 'uOver', 'uCoverage'],
  ShaderId.denoiseChroma: const ['uInRect', 'uValidRect', 'uKernel', 'uTaps', 'uInv2s2', 'uDirect', 'uImage'],
  ShaderId.sharpen: const [
    'uInRect', 'uBlurRect', 'uValidRect', 'uKernel', 'uTaps', 'uAmount', 'uRadius', 'uMasking', 'uHalo', //
    'uImage', 'uBlur',
  ],
  ShaderId.sharpenBlur: const ['uInRect', 'uValidRect', 'uKernel', 'uTaps', 'uImage'],
  ShaderId.geometryWarp: const [
    'uRowX', 'uRowY', 'uRowW', 'uLens', 'uK1234', 'uK5', 'uSrcFrame', 'uTexRect', 'uClampRect', //
    'uColor', 'uVig', 'uDebug', 'uDither', 'uSrcTexels', 'uSrcScale', 'uMode', 'uTaps', 'uInput',
  ],
  ShaderId.dabCoverage: const [
    'uPts', 'uGroups', 'uChunkBox', 'uChunk', 'uLast', 'uTip', 'uOut', 'uPrevRect', 'uPrev',
  ],
  ShaderId.dabCoverageGated: const [
    'uPts', 'uGroups', 'uChunkBox', 'uChunk', 'uLast', 'uTip', 'uOut', 'uPrevRect', //
    'uGate', 'uGuideRect', 'uGuideValid', 'uLastRef', 'uRefs', 'uPrev', 'uGuide',
  ],
  ShaderId.maskCompose: const [
    'uOutput', 'uMask', 'uCompOp', 'uCompA', 'uCompB', 'uColorX', 'uColorU', 'uColorV', 'uColorR', 'uSize', //
    'uCov0', 'uCov1', 'uCov2', 'uDeveloped',
  ],
  ShaderId.edgeRefineCoeff: const ['uGuideRect', 'uCovRect', 'uLayer', 'uParam', 'uGuide', 'uCov'],
  ShaderId.edgeRefineMean: const ['uCoeffRect', 'uGrid', 'uCoeff'],
  ShaderId.edgeRefineApply: const [
    'uGuideRect', 'uCovRect', 'uCoeffRect', 'uGrid', 'uLayer', 'uDecode', 'uGuide', 'uCov', 'uCoeff', //
  ],
  ShaderId.localApply: [
    'uSize',
    for (final d in localParamDefs) ?d.uniformName,
    'uTone',
    'uToneInfo',
    'uOutput',
    'uMask',
    'uCompOp',
    'uCompA',
    'uCompB',
    'uColorX',
    'uColorU',
    'uColorV',
    'uColorR',
    'uDither',
    'uInput',
    'uCov0',
    'uCov1',
    'uCov2',
    'uDeveloped',
  ],
  ShaderId.historyApply: const [
    'uSize', 'uOutput', 'uMask', 'uCompOp', 'uCompA', 'uCompB', 'uColorX', 'uColorU', 'uColorV', 'uColorR', //
    'uDither', 'uInput', 'uSnapshot', 'uCov0', 'uCov1', 'uCov2', 'uDeveloped',
  ],
  ShaderId.retouchClone: const [
    'uOffset', 'uCovFrame', 'uSrcLimit', 'uInRect', 'uValidRect', 'uInput', 'uCoverage',
  ],
  ShaderId.retouchHeal: const [
    'uOffset', 'uCovFrame', 'uSrcLimit', 'uInRect', 'uValidRect', 'uAux', 'uInput', 'uCoverage', //
    'uMembrane', 'uSourceMembrane',
  ],
  ShaderId.retouchHistory: const ['uCovFrame', 'uInRect', 'uOpacity', 'uSnapshot', 'uCoverage'],
};

/// 每个 shader 的 sampler，按 .frag 里的**声明顺序**：下标就是 `setImageSampler` 的下标
/// （见 [NamedUniforms] 的说明）。`test/architecture_test.dart` 核对它与 .frag 的声明顺序相同
const Map<ShaderId, List<String>> shaderSamplerNames = {
  ShaderId.develop: ['uImage', 'uLut', 'uLutB', 'uCurve'],
  ShaderId.denoise: ['uImage', 'uChroma'],
  ShaderId.denoiseChromaDown: ['uImage'],
  ShaderId.pyramidDown: ['uImage'],
  ShaderId.scaleLevel: ['uImage'],
  ShaderId.narrow: ['uImage'],
  ShaderId.wideMix: ['uUnder', 'uOver', 'uCoverage'],
  ShaderId.denoiseChroma: ['uImage'],
  ShaderId.sharpen: ['uImage', 'uBlur'],
  ShaderId.sharpenBlur: ['uImage'],
  ShaderId.geometryWarp: ['uInput'],
  ShaderId.dabCoverage: ['uPrev'],
  ShaderId.dabCoverageGated: ['uPrev', 'uGuide'],
  ShaderId.maskCompose: ['uCov0', 'uCov1', 'uCov2', 'uDeveloped'],
  ShaderId.edgeRefineCoeff: ['uGuide', 'uCov'],
  ShaderId.edgeRefineMean: ['uCoeff'],
  ShaderId.edgeRefineApply: ['uGuide', 'uCov', 'uCoeff'],
  ShaderId.localApply: ['uInput', 'uCov0', 'uCov1', 'uCov2', 'uDeveloped'],
  ShaderId.historyApply: ['uInput', 'uSnapshot', 'uCov0', 'uCov1', 'uCov2', 'uDeveloped'],
  ShaderId.retouchClone: ['uInput', 'uCoverage'],
  ShaderId.retouchHeal: ['uInput', 'uCoverage', 'uMembrane', 'uSourceMembrane'],
  ShaderId.retouchHistory: ['uSnapshot', 'uCoverage'],
};
