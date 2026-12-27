import 'dart:ui' as ui;

import '../../../core/registry/local_params.dart';
import '../shader_registry.dart';

/// Binds uniforms of all render graph shaders: floats, vectors and arrays by name, samplers by
/// their **declaration order** in [shaderSamplerNames].
///
/// Do not use `getImageSampler(name)` of dart:ui. It takes the index from the reflection list of
/// the shader bundle, which on Impeller (Vulkan) is not in declaration order, while the engine
/// binds textures in declaration order, so textures would be swapped. Floats are reflected as a
/// struct in declaration order, so names work for them.
///
/// Float offsets are looked up once per shader and name (`getUniformFloat(name).shaderIndex`) and
/// then used with `setFloat`. Looking them up on every binding is slow: dart:ui creates a slot
/// object with a WeakReference each time, and `getUniformVec4Array` creates the slots of the whole
/// array for every element.
///
/// [ShaderRegistry.shader] sets all floats to 0, because the engine does not clear uniform buffers.
/// This class records the names written; every binding function ends with [debugExpectAll], which
/// checks in debug builds that every declared uniform was set.
///
/// Only [ui.FilterQuality.none] and [ui.FilterQuality.low] are allowed. `medium` and `high` mean
/// different things on Skia and Impeller, and `high` is not reproducible on Impeller.
final class NamedUniforms {
  final ShaderId id;

  /// Whether this is the wide variant of [id], whose input and result are wide images
  /// (`core/wide.frag`). The uniforms are the same.
  final bool wide;
  final ui.FragmentShader shader;
  final Set<String> _set = {};

  NamedUniforms._(this.id, this.wide, this.shader);

  /// Creates and wraps a shader for [id], or its wide variant with [wide]. Must be [dispose]d after
  /// the last draw has been recorded.
  factory NamedUniforms.of(ShaderRegistry registry, ShaderId id, {bool wide = false}) {
    assert(() {
      debugLiveCount++;
      return true;
    }());
    return NamedUniforms._(id, wide, registry.shader(id, wide: wide));
  }

  /// Number of instances not yet disposed, counted in debug builds only. Returns to its earlier
  /// value after each render.
  static int debugLiveCount = 0;

  /// Disposes the shader. The engine copies uniforms and samplers when a draw is recorded, so the
  /// shader is not needed afterwards.
  ///
  /// Required, because a `FragmentShader` keeps the images bound to it alive: their textures would
  /// otherwise stay until garbage collection even after the images are disposed.
  void dispose() {
    shader.dispose();
    assert(() {
      debugLiveCount--;
      return true;
    }());
  }

  /// Offset and count of floats by shader and name. All instances of a shader share the layout.
  static final Map<ShaderId, Map<String, ({int offset, int size})>> _layout = {};

  /// Returns the offset of the first float of [name]. With [vec4Array], size counts the floats of
  /// the whole array. Looked up only once.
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

  /// Number of floats written last time to each vec4 array, so that the next write clears only what
  /// it does not cover.
  final Map<String, int> _arrayWritten = {};

  /// Sets `uniform vec4 name[n]` from [values] in groups of 4. Missing elements are 0.
  ///
  /// A new shader is all 0 ([ShaderRegistry.shader]), so only what the last write covered needs
  /// clearing. For large arrays such as `uPts[256]` in `dab_coverage.frag`, each draw writes only
  /// the part it uses.
  void vec4Array(String name, List<double> values) {
    final s = _slot(name, vec4Array: true);
    assert(values.length <= s.size, '$name has only ${s.size ~/ 4} elements');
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
      'render nodes may only sample with none or low ($name uses $filterQuality)',
    );
    shader.setImageSampler(samplerIndexOf(id, name), image, filterQuality: filterQuality);
    _set.add(name);
  }

  /// Returns the position of [name] among the samplers that [id] declares. The engine binds
  /// textures in declaration order, see the class comment.
  static int samplerIndexOf(ShaderId id, String name) {
    final i = shaderSamplerNames[id]?.indexOf(name) ?? -1;
    if (i < 0) throw ArgumentError('${id.asset} has no sampler $name');
    return i;
  }

  /// Checks in debug builds that all [names] have been written. Every binding function lists all
  /// uniforms of its shader.
  void debugExpectAll(Iterable<String> names) {
    assert(() {
      final missing = [for (final n in names) if (!_set.contains(n)) n];
      if (missing.isNotEmpty) {
        throw StateError('uniforms not set: ${missing.join(', ')}');
      }
      return true;
    }());
  }

  static double _finite(String name, double v) {
    assert(v.isFinite, 'uniform $name is not finite: $v');
    return v.isFinite ? v : 0.0;
  }
}

/// All uniforms that each shader declares (floats, vectors, arrays, samplers). Must match the .frag
/// files. Binding functions use it with [NamedUniforms.debugExpectAll].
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

/// Samplers of each shader in their **declaration order** in the .frag file, which must match. The
/// position is the index for `setImageSampler`, see [NamedUniforms].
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
