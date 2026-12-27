import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// A shader asset, listed under `flutter: shaders:` in pubspec.yaml.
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
  static const dabCoverageGated = ShaderId('assets/shaders/raster/dab_coverage_gated.frag');
  static const maskCompose = ShaderId('assets/shaders/mask/mask_compose.frag');
  static const edgeRefineCoeff = ShaderId('assets/shaders/mask/edge_refine_coeff.frag');
  static const edgeRefineMean = ShaderId('assets/shaders/mask/edge_refine_mean.frag');
  static const edgeRefineApply = ShaderId('assets/shaders/mask/edge_refine_apply.frag');
  static const retouchClone = ShaderId('assets/shaders/retouch/clone.frag');
  static const retouchHeal = ShaderId('assets/shaders/retouch/heal.frag');
  static const retouchHistory = ShaderId('assets/shaders/retouch/history.frag');

  /// Shaders of the render graph, all bound by name (`shaderUniformNames`, `shaderSamplerNames`).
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
    dabCoverageGated,
    maskCompose,
    edgeRefineCoeff,
    edgeRefineMean,
    edgeRefineApply,
    retouchClone,
    retouchHeal,
    retouchHistory,
  };

  /// Number of float uniforms the shader declares, with arrays expanded and without samplers.
  ///
  /// The engine does not initialize the uniform buffer; [newShader] zeroes this many floats.
  int get floatCount => _floatCounts[asset]!;

  /// All shaders that nodes of the render graph may use.
  static Set<ShaderId> get all => v2;

  /// Converts a wide image to 8 bits. Only for wide-range photos, like [wideMix].
  static const narrow = ShaderId('assets/shaders/core/wide.frag');
  static const wideMix = ShaderId('assets/shaders/core/wide_mix.frag');

  /// Shaders with a wide version ([wideAsset]), loaded on first use ([ShaderRegistry.loadWide]).
  static const wide = {
    narrow,
    wideMix,
    develop,
    denoise,
    denoiseChromaDown,
    denoiseChroma,
    pyramidDown,
    scaleLevel,
    geometryWarp,
    localApply,
    historyApply,
    retouchClone,
    retouchHeal,
  };

  /// Asset of the wide version, built from the same source with wide images (core/wide.frag). For
  /// the shaders in `retouch/` it is one folder up: an `#include` path starts at the folder of the
  /// wide version and must not contain `..`, which the shader compiler does not resolve on Windows.
  String get wideAsset => this == narrow || this == wideMix
      ? asset
      : asset.replaceFirst('/retouch/', '/').replaceFirst('.frag', '_wide.frag');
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
  'assets/shaders/core/wide.frag': 2,
  'assets/shaders/core/wide_mix.frag': 3,
  'assets/shaders/core/local_apply.frag': 373,
  'assets/shaders/core/history_apply.frag': 238,
  'assets/shaders/raster/dab_coverage.frag': 1360,
  'assets/shaders/raster/dab_coverage_gated.frag': 1436,
  'assets/shaders/mask/mask_compose.frag': 234,
  'assets/shaders/mask/edge_refine_coeff.frag': 16,
  'assets/shaders/mask/edge_refine_mean.frag': 8,
  'assets/shaders/mask/edge_refine_apply.frag': 24,
  'assets/shaders/retouch/clone.frag': 20,
  'assets/shaders/retouch/heal.frag': 22,
  'assets/shaders/retouch/history.frag': 9,
};

/// Number of float uniforms of each program in the registry.
final _programFloatCount = Expando<int>('floatCount');

/// Creates a shader from [program] with all float uniforms set to 0.
///
/// The engine does not initialize the uniform buffer. Debug builds check the declared count.
ui.FragmentShader newShader(ui.FragmentProgram program) {
  final shader = program.fragmentShader();
  final count = _programFloatCount[program];
  assert(count != null, 'FragmentProgram must come from ShaderRegistry');
  if (count == null) return shader;
  for (var i = 0; i < count; i++) {
    shader.setFloat(i, 0);
  }
  assert(_hasExactFloatCount(shader, count), 'uniform count is not $count');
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

/// Thrown when shaders that a render needs did not load. The whole render fails; no pass is
/// skipped.
class ShaderNotReady implements Exception {
  final List<ShaderId> missing;
  const ShaderNotReady(this.missing);

  @override
  String toString() =>
      'ShaderNotReady: ${missing.map((s) => s.asset).join(', ')}';
}

/// Registry of the required shaders. Throws [ShaderNotReady] for missing programs and never returns
/// null.
///
/// A shader that failed to load only fails the renders that use it.
class ShaderRegistry {
  final Map<ShaderId, ui.FragmentProgram> _programs;

  /// Shaders that failed to load, with the reason.
  final Map<ShaderId, Object> failures;

  /// Wide versions, loaded by the first render of a wide-range photo ([loadWide]).
  Future<Map<ShaderId, ui.FragmentProgram>>? _wideLoading;
  Map<ShaderId, ui.FragmentProgram> _wide = const {};

  ShaderRegistry._(this._programs, this.failures);

  /// Creates a registry from loaded programs, for tests.
  ShaderRegistry.of(Map<ShaderId, ui.FragmentProgram> programs)
    : _programs = Map.unmodifiable(programs),
      failures = const {} {
    programs.forEach((id, p) => _programFloatCount[p] = id.floatCount);
  }

  /// Loads [all] in parallel and creates each [ui.FragmentShader] once, which compiles it on the
  /// CPU without touching the GPU.
  static Future<ShaderRegistry> load(Set<ShaderId> all) async {
    final failures = <ShaderId, Object>{};
    final programs = await _load(all, (id) => id.asset, failures);
    return ShaderRegistry._(programs, Map.unmodifiable(failures));
  }

  static Future<Map<ShaderId, ui.FragmentProgram>> _load(
    Set<ShaderId> ids,
    String Function(ShaderId) assetOf,
    Map<ShaderId, Object> failures,
  ) async {
    final programs = <ShaderId, ui.FragmentProgram>{};
    await Future.wait(
      ids.map(
        (id) => ui.FragmentProgram.fromAsset(assetOf(id)).then(
          (p) {
            _programFloatCount[p] = id.floatCount;
            newShader(p).dispose();
            programs[id] = p;
          },
          onError: (Object e) {
            debugPrint('[ShaderRegistry] ${assetOf(id)} failed to load: $e');
            failures[id] = e;
          },
        ),
      ),
    );
    return Map.unmodifiable(programs);
  }

  /// Loads the wide versions. Must complete before a wide image is drawn. Throws [ShaderNotReady]
  /// when one fails.
  Future<void> loadWide() async {
    _wide = await (_wideLoading ??= _load(ShaderId.wide, (id) => id.wideAsset, {}));
    final missing = ShaderId.wide.difference(_wide.keys.toSet());
    if (missing.isNotEmpty) throw ShaderNotReady([...missing]);
  }

  bool has(ShaderId id) => _programs.containsKey(id);

  /// Returns a new shader for [id] with zeroed uniforms, or its [wide] version, which needs
  /// [loadWide] first. Throws [ShaderNotReady] when it is not loaded.
  ui.FragmentShader shader(ShaderId id, {bool wide = false}) =>
      newShader(wide ? _wide[id] ?? (throw ShaderNotReady([id])) : this[id]);

  ui.FragmentProgram operator [](ShaderId id) {
    final p = _programs[id];
    if (p == null) throw ShaderNotReady([id]);
    return p;
  }

  /// Returns the shaders of [ids] that are not loaded.
  List<ShaderId> missing(Iterable<ShaderId> ids) =>
      [for (final id in ids) if (!_programs.containsKey(id)) id];

  /// Returns a copy without [ids], for tests.
  ShaderRegistry without(Set<ShaderId> ids) => ShaderRegistry._(
    Map.unmodifiable({
      for (final e in _programs.entries)
        if (!ids.contains(e.key)) e.key: e.value,
    }),
    failures,
  );
}
