// Scans the source of lib/ and the shaders for patterns that are not allowed:
//
// 1. Pixel centers and coordinate conversions are written only in the geometry module
//    (lib/core/geometry/): no `± 0.5` arithmetic, no canvas.rotate / Matrix4.rotateZ on image
//    content, no homography solver and none of the removed conversion functions elsewhere.
// 2. Shaders come only from ShaderRegistry, and the develop uniforms are written in one place. The
//    `flutter: shaders:` list in pubspec.yaml matches ShaderId.all, and every shader registers as
//    many float uniforms as its .frag declares: the engine does not clear the uniform buffer, so
//    the registry zeroes that many.
// 3. Every field the document codec writes either changes the content fingerprint or is listed in
//    renderIrrelevant (see helpers/codec_field_audit.dart).
// 4. Render nodes sample only with FilterQuality.none or low. The inverse geometry exists only in
//    geometry_warp.frag. Shaders are bound by name.
// 5. Render nodes use neither advanced blend modes nor saveLayer, which are slow on Impeller.
//    Compositing happens in shaders; the canvas uses only Porter-Duff modes.
//
// Existing exceptions are listed per file with a count. A new file or a higher count fails, and so
// does a lower count, so the lists only shrink.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart' show kWarpNewtonIterations;
import 'package:e4pix/persistence/codec_v2/fingerprint.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/mask_fold.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';
import 'package:e4pix/render/tone_curve.dart';

import 'helpers/codec_field_audit.dart';
import 'helpers/shader_division_scan.dart';
import 'helpers/shader_loop_scan.dart';

const _geometryDir = 'lib/core/geometry/';

/// `± 0.5` arithmetic: an operand before it (identifier, closing parenthesis or bracket) and no
/// further digits after it.
final _halfPixel = RegExp(r'[\w)\]]\s*[+-]\s*0\.5(?![\d])');

/// Rotates image content.
final _rotate = RegExp(r'\bcanvas\.rotate\(|\.rotateZ\(');

/// Calls or definitions of the removed conversion functions.
final _shimCall = RegExp(
  r'\b(inverseMap|outputToSourceNorm|outputToSourceOffset|forwardToOutputNorm|'
  r'screenToSourceNorm|sourceToScreenNorm|sourceRadiusToScreen|canvasApplyCrop|'
  r'drawSourceImageCropped)\(',
);

/// Homography solvers.
final _homography = RegExp(r'\b(solveHomography|computeInverseHomography8x8)\(');

/// Files that may contain `± 0.5`, with the count.
const _halfPixelAllowed = <String, int>{
  // Pixel centers when scaling the SAM input and sampling the mask back.
  'lib/services/local/sam_session.dart': 8,
  // HDR merge, which is independent of the edit geometry.
  'lib/services/hdr/hdr_fusion_service.dart': 2,
  // Closes the gaps between histogram bars. Drawing, not a coordinate conversion.
  'lib/widgets/develop/histogram_panel.dart': 2,
  // "+0.5 EV" in the text of the prompt.
  'lib/services/ai/ai_color_service.dart': 1,
};

/// Files that may rotate, with the count.
const _rotateAllowed = <String, int>{
  // The angle marks on the crop dial, not image content.
  'lib/widgets/preview/crop_overlay.dart': 1,
};

/// Files that may contain the removed conversion functions: none.
const _shimFiles = <String>{};

/// Files outside the geometry module that may solve a homography: none.
const _homographyFiles = <String>{};

/// Loading or creating a shader, allowed only in the registry.
final _shaderCreation = RegExp(r'\bFragmentProgram\.fromAsset\(|\.fragmentShader\(\)');
const _shaderCreationFiles = {'lib/render/graph/shader_registry.dart'};

/// Writes the uniforms of develop.frag. Allowed only in the file that defines
/// `applyDocDevelopUniforms` and in its one caller, the develop node.
final _developUniforms = RegExp(r'\bapplyDocDevelopUniforms\(');
const _developUniformFiles = {
  'lib/render/develop_uniforms.dart',
  'lib/render/graph/v2/doc_executor.dart',
};

/// Filter qualities that render nodes may not use, in lib/render/ and lib/retouch/. Medium and high
/// mean different things in Skia and Impeller, and high makes a render on Impeller unrepeatable.
/// Flutter's paintImage defaults to medium.
final _highFilter = RegExp(r'FilterQuality\.(medium|high)\b|\bpaintImage\(');
const _filterScanDirs = ['lib/render/', 'lib/retouch/'];
const _highFilterAllowed = <String, int>{
  // Watermark and frame of an export: not part of the render graph. Scales the final image into the
  // frame, and draws the background and the large logo the way the preview does.
  'lib/render/export/watermark_exporter.dart': 3,
};

/// Advanced blend modes (all but Porter-Duff) and saveLayer, in lib/render/ and lib/retouch/. For
/// an advanced mode Impeller first reads the target back as a texture and blends in a shader.
final _slowCompositing = RegExp(
  r'\bsaveLayer\(|BlendMode\.(lighten|darken|screen|multiply|overlay|colorDodge|colorBurn|hardLight|'
  r'softLight|difference|exclusion|hue|saturation|color|luminosity)\b',
);
const _slowCompositingAllowed = <String, int>{
  // Blurred watermark background, drawn once per export.
  'lib/render/export/watermark_exporter.dart': 1,
};

/// Uniforms of the inverse geometry (lens polynomial, inverse homography). Only geometry_warp.frag
/// may have them.
final _geometryInverseShader = RegExp(r'\b(uK1|uInvHomography|uRowW|NEWTON_ITERATIONS)\b');
const _geometryInverseShaders = {
  'assets/shaders/core/geometry_warp.frag',
};

/// Divisions in shaders that may stay although both operands come only from uniforms (scan:
/// helpers/shader_division_scan.dart). Key: the line of code. Value: why it may stay.
///
/// All others are computed in Dart and passed as uniforms (`lib/render/float32.dart`: `f32Div` for
/// two variables, `f32DivByConst` for a literal divisor). GPU division may not round correctly, and
/// the software rasterizer on the host compiles a division by a constant to a multiplication by the
/// reciprocal, so the backends would disagree.
const _uniformDivisionAllowed = <String, Map<String, String>>{
  'assets/shaders/develop.frag': {
    // Grain cell size, scaled with the output height (reference height / 1000). Neither way of
    // computing it in Dart matches both the phone and the Windows GPU, which divide by a constant
    // differently, so grain would change visibly on one of them.
    'float cellPx = max(uGrainSize * sizeRatio * CELL * (max(uGrainRefHeight, 1.0) / REF), 0.5);':
        '挪到 Dart 的两种算法各在一台设备上超过界限（Windows 0.95% / 手机 0.52% 的像素差 1 级），没有改',
  },
  'assets/shaders/raster/dab_coverage.frag': {
    // Direction of a segment, normalized. One draw has 8 chunks of 32 points; a vec2 for the
    // direction of every segment would exceed the size limit of the uniform block. An error in the
    // last bit is not amplified: it only scales the offset from the pixel to the segment's end, and
    // the functions compared with io.x and io.y are continuous at the boundary.
    'vec2 dir = ab / len;': '方向放不进 uniform 块；误差不乘层的坐标',
    // Clamps the texture coordinates that read uPrev to half a texel from its edge. uPrev is read
    // nearest-neighbor at 1:1, so the coordinates lie on texel centers and an error in the last bit
    // is far smaller than the half texel to the edge.
    'vec2 uv = clamp((p - uPrevRect.xy) / size, 0.5 / size, 1.0 - 0.5 / size);': '只做最近邻取样的纹理坐标',
  },
  // dab_coverage.frag plus the color gate: the same two lines, for the same reasons.
  'assets/shaders/raster/dab_coverage_gated.frag': {
    'vec2 dir = ab / len;': '方向放不进 uniform 块；误差不乘层的坐标',
    'vec2 uv = clamp((p - uPrevRect.xy) / size, 0.5 / size, 1.0 - 0.5 / size);': '只做最近邻取样的纹理坐标',
  },
};

/// Tasks that wait until no animation is running. Riverpod always keeps a next-frame callback
/// registered, which Flutter counts as a running animation: a task with a priority below animation
/// never runs, and the idle app polls for it forever.
final _idleTask = RegExp(r'\bscheduleTask\(');

/// Reads the system time.
final _wallClock = RegExp(r'\bDateTime\.(now|timestamp)\(\)');

/// Every read of the system time (`DateTime.now()`) in lib/. It may only serve as a timestamp:
/// written to a file, used in an id or a file name, or shown as a time or an age.
///
/// Elapsed time (throttle, debounce, grace period, timeout) is measured with `monotonicNow()` from
/// `lib/utils/monotonic.dart`. The system time can be set back, and a comparison with an earlier
/// reading then stays true for too long.
///
/// Key: a piece of the line. Value: what it is used for.
const _wallClockAllowed = <String, Map<String, String>>{
  'lib/core/document/node_id.dart': {
    '(now ?? DateTime.now()).millisecondsSinceEpoch': '新建对象的 id 里的时间戳',
  },
  'lib/persistence/codec_v2/sidecar_v2.dart': {
    "'at': (at ?? DateTime.now())": '写进 sidecar 的保存时刻（writer.at）',
  },
  'lib/persistence/codec_v2/sidecar_v2_io.dart': {
    'quarantineWithAssets(path, DateTime.now())': '读不懂的 sidecar 改名保留时，文件名里的时间戳',
  },
  'lib/services/export/sidecar_service.dart': {
    '_quarantine(path, DateTime.now())': 'v1：读不懂的 sidecar 改名保留时，文件名里的时间戳',
    'final now = DateTime.now();': 'v1：写进 sidecar 的 savedAt',
  },
  'lib/services/app/preferences_file.dart': {
    'quarantine(path, DateTime.now())': '坏了的设置文件改名保留时，文件名里的时间戳',
  },
  'lib/screens/debug_log_screen.dart': {
    'final now = DateTime.now();': '显示日志的时间：是今天的只显示时分秒',
    '_timeFilterCutoff = DateTime.now().subtract(':
        '「最近 1 / 5 分钟的日志」：与日志条目的时间戳比，两边是同一个钟；只影响调试界面显示哪些条目',
  },
  'lib/services/debug/debug_log_service.dart': {
    'final now = DateTime.now();': '日志行的时间戳（子 isolate 直接写文件）、导出的日志文件名',
    'LogEntry(DateTime.now(), message': '日志条目的时间戳',
    'final from = (now ?? DateTime.now()).subtract(': '反馈问题带上最近两天的日志：与日志条目的时间戳比，两边是同一个钟',
  },
  'lib/screens/develop_screen.dart': {
    'final baseId = DateTime.now().microsecondsSinceEpoch;': '导出任务的 id',
  },
  'lib/services/ai/ai_color_service.dart': {
    'final ts = DateTime.now().millisecondsSinceEpoch;': 'AI 建议生成的局部调整的 id',
  },
  'lib/services/ai/ai_input_renderer.dart': {
    r'e4pix_ai_${DateTime.now().millisecondsSinceEpoch}.jpg': '给 AI 的输入图的临时文件名',
  },
  'lib/services/camera/gphoto2_camera_controller.dart': {
    'now ?? (() => DateTime.now())': '联机收件夹的名字；以前留下的收件夹是不是一天没有动过（和文件的修改时间比）',
  },
  'lib/services/app/upgrade_backup.dart': {
    'final time = DateTime.now().toIso8601String()': '备份文件夹的名字',
  },
  'lib/services/feedback/feedback_log.dart': {
    'final now = DateTime.now();': '反馈日志的文件名',
  },
  'lib/services/hdr/raw_merge_job.dart': {
    r'$pid-${DateTime.now().microsecondsSinceEpoch}-': '合成 RAW 时临时文件名里的时间：只为不和别的一次重名',
  },
  'lib/services/watermark/watermark_asset_manager.dart': {
    'final stamp = DateTime.now().millisecondsSinceEpoch;': '导入的水印素材的文件名',
  },
  'lib/state/document/document_state.dart': {
    'time: DateTime.now(),': '历史记录条目的时间（历史面板显示「多久以前」）',
  },
  'lib/state/params/history_panel_state.dart': {
    'var at = DateTime.now().toUtc();': '快照的创建时间（写进 sidecar）',
  },
  'lib/state/tether/tether_state.dart': {
    'lastShotAt: DateTime.now()': '联机拍摄：最近一张的时间（界面显示「多久以前」）',
    'detectedAt: DateTime.now(),': '联机拍摄：发现这张照片的时间（排序、显示）',
  },
  'lib/widgets/develop/sections/history_panel_sheet.dart': {
    'final diff = DateTime.now().difference(dt);': '历史面板显示「多久以前」：只是显示，系统时间变了显示跟着变',
  },
  'lib/widgets/tether/tether_widgets.dart': {
    'final s = DateTime.now().difference(t).inSeconds;': '联机面板显示「多久以前」：只是显示',
  },
};

/// Capability probes that take no part in rendering. Used only by test/shader_capability_test.dart.
const _probeShaders = {'assets/shaders/probe/shader_capability_probe.frag'};

/// Entries of the `flutter: shaders:` list in pubspec.yaml.
Set<String> _pubspecShaders() {
  final lines = File('pubspec.yaml').readAsLinesSync();
  final start = lines.indexWhere((l) => l.trim() == 'shaders:');
  final out = <String>{};
  for (final l in lines.skip(start + 1)) {
    final t = l.trim();
    if (!t.startsWith('- ')) break;
    out.add(t.substring(2).trim());
  }
  return out;
}

/// Names of all uniforms declared in a .frag, samplers included.
List<String> _declaredUniformNames(String asset) {
  final decl = RegExp(r'^\s*uniform\s+\w+\s+(\w+)\s*(?:\[\d+\])?\s*;');
  return [
    for (final line in _codeLines(File(asset).readAsStringSync()))
      if (decl.firstMatch(line) case final m?) m.group(1)!,
  ];
}

/// Number of float uniforms declared in a .frag. Arrays count per element, samplers do not count.
int _declaredFloats(String asset) {
  const sizes = {
    'float': 1,
    'vec2': 2,
    'vec3': 3,
    'vec4': 4,
    'mat2': 4,
    'mat3': 9,
    'mat4': 16,
  };
  final decl = RegExp(r'^\s*uniform\s+(\w+)\s+\w+\s*(?:\[(\d+)\])?\s*;');
  var n = 0;
  for (final line in _codeLines(File(asset).readAsStringSync())) {
    final m = decl.firstMatch(line);
    if (m == null) continue;
    final size = sizes[m.group(1)];
    if (size == null) continue; // sampler2D
    n += size * int.parse(m.group(2) ?? '1');
  }
  return n;
}

/// Source lines without comments. Lines inside a block comment are dropped whole.
List<String> _codeLines(String src) {
  final out = <String>[];
  var inBlock = false;
  for (var line in src.split('\n')) {
    if (inBlock) {
      final end = line.indexOf('*/');
      if (end < 0) continue;
      line = line.substring(end + 2);
      inBlock = false;
    }
    final start = line.indexOf('/*');
    if (start >= 0 && !line.contains('*/', start)) {
      line = line.substring(0, start);
      inBlock = true;
    }
    final c = line.indexOf('//');
    out.add(c >= 0 ? line.substring(0, c) : line);
  }
  return out;
}

/// [withLine] returns the whole trimmed line of each hit instead of only the match. [everywhere]
/// scans the geometry module too, which is skipped by default.
Map<String, List<String>> _scan(
  RegExp re, {
  List<String>? onlyDirs,
  bool withLine = false,
  bool everywhere = false,
}) {
  final hits = <String, List<String>>{};
  final files = Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.dart'));
  for (final f in files) {
    final path = f.path.replaceAll('\\', '/');
    if (!everywhere && path.startsWith(_geometryDir)) continue;
    if (onlyDirs != null && !onlyDirs.any(path.startsWith)) continue;
    final lines = _codeLines(f.readAsStringSync());
    for (var i = 0; i < lines.length; i++) {
      for (final m in re.allMatches(lines[i])) {
        hits.putIfAbsent(path, () => []).add('$path:${i + 1}: ${withLine ? lines[i].trim() : m.group(0)}');
      }
    }
  }
  return hits;
}

/// Compares the hits with the allowed counts. Both more and fewer are reported.
List<String> _checkCounts(
  Map<String, List<String>> hits,
  Map<String, int> allowed,
) {
  final bad = <String>[];
  for (final e in hits.entries) {
    final max = allowed[e.key] ?? 0;
    if (e.value.length > max) {
      bad.add('${e.key}：${e.value.length} 处（白名单 $max）\n  ${e.value.join('\n  ')}');
    }
  }
  for (final e in allowed.entries) {
    final n = hits[e.key]?.length ?? 0;
    if (n < e.value) bad.add('${e.key}：只剩 $n 处，把白名单收紧到 $n');
  }
  return bad;
}

void main() {
  test('几何模块之外没有新的「± 0.5」像素中心算式', () {
    final bad = _checkCounts(_scan(_halfPixel), _halfPixelAllowed);
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('几何模块之外不用 canvas.rotate / rotateZ 旋转图像内容', () {
    final bad = _checkCounts(_scan(_rotate), _rotateAllowed);
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('旧换算函数只剩 shim，没有调用方', () {
    final hits = _scan(_shimCall);
    final bad = [
      for (final e in hits.entries)
        if (!_shimFiles.contains(e.key)) ...e.value,
    ];
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('单应求解只在几何模块', () {
    final hits = _scan(_homography);
    final bad = [
      for (final e in hits.entries)
        if (!_homographyFiles.contains(e.key)) ...e.value,
    ];
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('shader 只从 ShaderRegistry 取', () {
    final hits = _scan(_shaderCreation);
    final bad = [
      for (final e in hits.entries)
        if (!_shaderCreationFiles.contains(e.key)) ...e.value,
    ];
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('develop uniform 只由 applyDocDevelopUniforms 写，只在新管线的 develop 节点调用', () {
    final hits = _scan(_developUniforms);
    final bad = [
      for (final e in hits.entries)
        if (!_developUniformFiles.contains(e.key)) ...e.value,
    ];
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('pubspec 的 shaders 与 ShaderId.all、ShaderId.wide 一一对应（探针除外）', () {
    expect(
      _pubspecShaders().difference(_probeShaders),
      {for (final id in ShaderId.all) id.asset, for (final id in ShaderId.wide) id.wideAsset},
    );
  });

  test('宽版的 shader 就是普通版加 #define WIDE', () {
    for (final id in ShaderId.wide.where((id) => id.wideAsset != id.asset)) {
      expect(
        _codeLines(File(id.wideAsset).readAsStringSync()).map((line) => line.trim()).where((line) => line.isNotEmpty),
        ['#define WIDE', '#include "${id.asset.substring(id.wideAsset.lastIndexOf('/') + 1)}"'],
        reason: id.wideAsset,
      );
    }
  });

  test('shader 的 #include 里没有 ..（Windows 的着色器编译器不认）', () {
    final bad = [
      for (final file in Directory('assets/shaders').listSync(recursive: true).whereType<File>())
        if (RegExp(r'#include\s*"[^"]*\.\.').hasMatch(file.readAsStringSync())) file.path,
    ];
    expect(bad, isEmpty);
  });

  test('每个 shader 声明的 float uniform 个数与 .frag 一致', () {
    final bad = [
      for (final id in {...ShaderId.all, ...ShaderId.wide})
        if (_declaredFloats(id.asset) != id.floatCount)
          '${id.asset}：.frag 里 ${_declaredFloats(id.asset)} 个，登记 ${id.floatCount} 个',
    ];
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('编解码器的每个字段要么参与指纹，要么在 renderIrrelevant 里', () {
    final r = auditCodecFields();
    expect(r.violations, isEmpty, reason: r.violations.join('\n'));
    expect(
      r.unverifiable,
      isEmpty,
      reason: '没有找到被解码器原样接受的改动：\n${r.unverifiable.join('\n')}',
    );
    // Every entry of renderIrrelevant occurs in the encoding, so none is outdated.
    final missing = renderIrrelevantEntries().difference(r.changed.keys.toSet());
    expect(missing, isEmpty, reason: '编码里没有这些键：$missing');
    // Every kind of object has been checked, with at least one field.
    expect(r.changed.keys.map((e) => e.$1).toSet(), {
      FpKind.document, FpKind.local, FpKind.component, FpKind.stroke,
      FpKind.retouchStroke, FpKind.retouchLayer, FpKind.snapshot,
    });
    expect(r.changed.length, greaterThan(100));
  });

  test('渲染节点只用 FilterQuality.none / low 采样（§3.5.10）', () {
    final bad = _checkCounts(_scan(_highFilter, onlyDirs: _filterScanDirs), _highFilterAllowed);
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('渲染节点不用高级混合和 saveLayer（阶段 6 子步骤 b）', () {
    final bad = _checkCounts(
      _scan(_slowCompositing, onlyDirs: _filterScanDirs),
      _slowCompositingAllowed,
    );
    expect(bad, isEmpty, reason: bad.join('\n'));
  });

  test('光栅化器的常量与 dab_coverage.frag 一致；uniform 不超过 Impeller 的上限', () {
    final frag = File('assets/shaders/raster/dab_coverage.frag').readAsStringSync();
    int constant(String name) =>
        int.parse(RegExp('const int $name = (\\d+);').firstMatch(frag)!.group(1)!);
    int array(String name) =>
        int.parse(RegExp('uniform vec4 $name\\[(\\d+)\\];').firstMatch(frag)!.group(1)!);
    expect(constant('MAX_CHUNKS'), kStrokeChunksPerDraw);
    expect(constant('CHUNK_PTS'), kStrokeChunkPoints);
    // Each chunk stores 32 points in 8 groups.
    expect(array('uPts'), kStrokeChunksPerDraw * kStrokeChunkPoints);
    expect(array('uGroups'), kStrokeChunksPerDraw * constant('CHUNK_GROUPS'));
    expect(array('uChunkBox'), kStrokeChunksPerDraw);
    expect(array('uChunk'), kStrokeChunksPerDraw);
    // The version with the color gate has its own number of chunks per draw and otherwise the
    // layout of dab_coverage.frag. Each chunk has 8 vec4 of reference colors, plus one that is
    // never read.
    final gated = File('assets/shaders/raster/dab_coverage_gated.frag').readAsStringSync();
    int gc(String name) => int.parse(RegExp('const int $name = (\\d+);').firstMatch(gated)!.group(1)!);
    int ga(String name) => int.parse(RegExp('uniform vec4 $name\\[(\\d+)\\];').firstMatch(gated)!.group(1)!);
    expect(gc('MAX_CHUNKS'), kStrokeGatedChunksPerDraw);
    expect(gc('CHUNK_PTS'), kStrokeChunkPoints);
    expect(ga('uPts'), kStrokeGatedChunksPerDraw * kStrokeChunkPoints);
    expect(ga('uGroups'), kStrokeGatedChunksPerDraw * gc('CHUNK_GROUPS'));
    expect(ga('uChunkBox'), kStrokeGatedChunksPerDraw);
    expect(ga('uChunk'), kStrokeGatedChunksPerDraw);
    expect(ga('uRefs'), kStrokeGatedChunksPerDraw * gc('CHUNK_GROUPS') + 1);
    // impellerc limits the uniform buffer of a runtime stage on Vulkan to 6208 bytes. Compilation
    // fails above that.
    for (final id in ShaderId.all) {
      expect(id.floatCount * 4, lessThanOrEqualTo(6208), reason: id.asset);
    }
  });

  test('几何逆只在 geometry_warp.frag；牛顿次数与 kWarpNewtonIterations 相同', () {
    final bad = <String>[];
    for (final f in Directory('assets/shaders').listSync(recursive: true).whereType<File>()) {
      final path = f.path.replaceAll('\\', '/');
      if (!path.endsWith('.frag') || _geometryInverseShaders.contains(path)) continue;
      final lines = _codeLines(f.readAsStringSync());
      for (var i = 0; i < lines.length; i++) {
        if (_geometryInverseShader.hasMatch(lines[i])) {
          bad.add('$path:${i + 1}: ${lines[i].trim()}');
        }
      }
    }
    expect(bad, isEmpty, reason: bad.join('\n'));
    final warp = File('assets/shaders/core/geometry_warp.frag').readAsStringSync();
    final m = RegExp(r'const int NEWTON_ITERATIONS = (\d+);').firstMatch(warp);
    expect(int.parse(m!.group(1)!), kWarpNewtonIterations);
  });

  test('shader 按名字绑定：shaderUniformNames 与 .frag 的声明逐一对应', () {
    expect(shaderUniformNames.keys.toSet(), {...ShaderId.v2, ...ShaderId.wide});
    for (final e in shaderUniformNames.entries) {
      expect(e.value.toSet(), _declaredUniformNames(e.key.asset).toSet(), reason: e.key.asset);
      expect(e.value.length, e.value.toSet().length, reason: '${e.key.asset}：名字重复');
    }
  });

  test('sampler 按声明顺序的下标绑定：shaderSamplerNames 与 .frag 的 sampler 声明顺序相同', () {
    // On Impeller (Vulkan), getImageSampler(name) of dart:ui does not return the declaration index,
    // although the engine binds by it (see named_uniforms.dart). The index may come only from this
    // table, so lib/ must not use getImageSampler.
    expect(shaderSamplerNames.keys.toSet(), {...ShaderId.v2, ...ShaderId.wide});
    final sampler = RegExp(r'^\s*uniform\s+sampler2D\s+(\w+)\s*;');
    for (final e in shaderSamplerNames.entries) {
      final declared = [
        for (final line in _codeLines(File(e.key.asset).readAsStringSync()))
          if (sampler.firstMatch(line) case final m?) m.group(1)!,
      ];
      expect(e.value, declared, reason: e.key.asset);
    }
    final uses = [
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>())
        if (f.path.endsWith('.dart'))
          for (final line in _codeLines(f.readAsStringSync()))
            if (line.contains('getImageSampler(')) '${f.path}: ${line.trim()}',
    ];
    expect(uses, isEmpty);
  });

  test('影调曲线：develop.frag 与 local_apply.frag 的实现逐字相同，表的常量与 ToneCurve 一致', () {
    String block(String asset) {
      final src = File(asset).readAsStringSync().replaceAll('\r\n', '\n');
      final a = src.indexOf('// ---- Tone curve: ');
      final b = src.indexOf('// ---- Tone curve (end) ----');
      expect(a, greaterThanOrEqualTo(0), reason: asset);
      expect(b, greaterThan(a), reason: asset);
      return src.substring(a, b);
    }

    final dev = block('assets/shaders/develop.frag');
    expect(block('assets/shaders/core/local_apply.frag'), dev);
    double constant(String name) =>
        double.parse(RegExp('const (?:int|float) $name = ([0-9.]+);').firstMatch(dev)!.group(1)!);
    expect(constant('TONE_VEC4') * 4, ToneCurve.samples);
    expect(constant('TONE_VMAX'), ToneCurve.vMax);
    expect(constant('TONE_KNEE'), ToneCurve.knee);
    for (final asset in ['assets/shaders/develop.frag', 'assets/shaders/core/local_apply.frag']) {
      expect(
        File(asset).readAsStringSync(),
        contains('uniform vec4 ${asset.contains('develop') ? ' ' : ''}uTone[${ToneCurve.samples ~/ 4}];'),
        reason: asset,
      );
    }
  });

  test('蒙版折叠、颜色的距离：mask_compose.frag、local_apply.frag、history_apply.frag 的实现逐字相同，容量与 Dart 的常量一致', () {
    const assets = [
      'assets/shaders/mask/mask_compose.frag',
      'assets/shaders/core/local_apply.frag',
      'assets/shaders/core/history_apply.frag',
    ];
    String block(String asset, String name) {
      final src = File(asset).readAsStringSync().replaceAll('\r\n', '\n');
      final a = src.indexOf('// ---- $name: ');
      final b = src.indexOf('// ---- $name (end) ----');
      expect(a, greaterThanOrEqualTo(0), reason: '$asset $name');
      expect(b, greaterThan(a), reason: '$asset $name');
      return src.substring(a, b);
    }

    for (final name in ['Mask fold', 'Color distance']) {
      final ref = block(assets.first, name);
      for (final asset in assets.skip(1)) {
        expect(block(asset, name), ref, reason: '$asset $name');
      }
    }
    final fold = block(assets.first, 'Mask fold'), distance = block(assets.first, 'Color distance');
    expect(fold, contains('const int MASK_COMPONENTS = $kMaskFoldComponents;'));
    // The fold calls the shared function and has no copy of its own.
    expect(fold, contains('colorDistance('));
    expect(fold, isNot(contains('float colorDistance(')));
    expect(distance, contains('float colorDistance('));
    expect(distance, contains('vec3 colorFeature('));
    for (final asset in assets) {
      final src = File(asset).readAsStringSync();
      expect(src.indexOf('// ---- Color distance: '), lessThan(src.indexOf('// ---- Mask fold: ')), reason: asset);
      for (final name in ['uCompOp', 'uCompA', 'uCompB', 'uColorX', 'uColorU', 'uColorV', 'uColorR']) {
        expect(src, contains('uniform vec4 $name[$kMaskFoldComponents];'), reason: asset);
      }
      final cov = [
        for (final n in shaderSamplerNames[ShaderId(asset)]!)
          if (n.startsWith('uCov')) n,
      ];
      expect(cov, [for (var i = 0; i < kMaskFoldTextures; i++) 'uCov$i'], reason: asset);
    }
    // Luminance and color ranges are evaluated in the fold and have no shader of their own.
    expect(File('assets/shaders/mask/range_mask.frag').existsSync(), isFalse);
  });

  test('8 位量化的抖动：写图像的六个 shader 里的实现逐字相同，输出都经过它', () {
    const assets = [
      'assets/shaders/denoise.frag',
      'assets/shaders/core/pyramid_down.frag',
      'assets/shaders/core/geometry_warp.frag',
      'assets/shaders/develop.frag',
      'assets/shaders/core/local_apply.frag',
      'assets/shaders/core/history_apply.frag',
    ];
    String block(String src, String asset) {
      final a = src.indexOf('// ---- 8-bit dither: ');
      final b = src.indexOf('// ---- 8-bit dither (end) ----');
      expect(a, greaterThanOrEqualTo(0), reason: asset);
      expect(b, greaterThan(a), reason: asset);
      return src.substring(a, b);
    }

    final first = File(assets.first).readAsStringSync().replaceAll('\r\n', '\n');
    final ref = block(first, assets.first);
    // Amplitude ±(0.5 − 1/64) level, one dither value for the three channels, and a hash without
    // sin.
    expect(ref, contains('(1.0 - 1.0 / 32.0)'));
    expect(ref, contains('float ditherNoise(vec2 pixel)'));
    expect(ref, isNot(contains('sin(')));
    for (final asset in assets) {
      final src = File(asset).readAsStringSync().replaceAll('\r\n', '\n');
      expect(block(src, asset), ref, reason: asset);
      expect(src, contains(RegExp(r'^uniform vec4\s+uDither;', multiLine: true)), reason: asset);
      // The one exit that writes the image goes through quantize8 or quantize8Near: one use outside
      // the shared part and the macros.
      final outside = src.replaceFirst(ref, '').replaceAll(RegExp('^#define .*', multiLine: true), '');
      expect(RegExp(r'quantize8(Near)?\(').allMatches(outside).length, 1, reason: asset);
    }
    // No other shader dithers: coverage, masks, sharpening, retouch tools, intermediates that hold
    // 16 bits in two bytes.
    for (final id in ShaderId.v2) {
      if (assets.contains(id.asset)) continue;
      expect(File(id.asset).readAsStringSync(), isNot(contains('ditherNoise(')), reason: id.asset);
    }
  });

  test('渲染缓存的键是 64 位的内容键，不用 Object.hash（阶段 6 子步骤 g）', () {
    // Object.hash has only 29 bits in Dart. With many cache entries, a collision would silently
    // show the wrong content. All keys go through contentKey or retouchKey (64-bit FNV-1a). In
    // these files Object.hash may occur only in hashCode, for Map and Set.
    const files = [
      'lib/render/tiles/tile_key.dart',
      'lib/render/tiles/tile_cache.dart',
      'lib/retouch/retouch_plan.dart',
      // The keys the executor puts in the cache come from TileKeyer, RetouchPlan or contentKey,
      // never from a node's fp, which is an Object.hash.
      'lib/render/graph/v2/doc_executor.dart',
    ];
    final bad = <String>[];
    for (final f in files) {
      final lines = File(f).readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trim();
        if (!line.contains('Object.hash') || line.startsWith('//')) continue;
        final context = lines.sublist(i < 2 ? 0 : i - 2, i + 1).join('\n');
        if (!context.contains('get hashCode')) bad.add('$f:${i + 1}: $line');
      }
    }
    expect(bad, isEmpty, reason: bad.join('\n'));
    // test/render/v2/tile_key_test.dart checks the cache keys field by field, with the same
    // traversal as the fingerprint check above.
    final audit = File('test/render/v2/tile_key_test.dart').readAsStringSync();
    expect(audit.contains('auditCodecFields('), isTrue);
  });

  test('shader 里没有只依赖 uniform 的除法：在 Dart 里算好传进去（阶段 6 审查的收尾，第 13 项）', () {
    // Division on a GPU may not round correctly: phone and desktop GPUs compute a · rcp(b). The
    // software rasterizer on the host rounds correctly, so render tests there cannot catch this.
    // Only the source can be checked.
    final bad = <String>[];
    final used = <String>{};
    final files = Directory('assets/shaders').listSync(recursive: true).whereType<File>();
    for (final f in files) {
      final asset = f.path.replaceAll('\\', '/');
      if (!asset.endsWith('.frag')) continue;
      final allowed = _uniformDivisionAllowed[asset] ?? const {};
      for (final d in scanUniformDivisionsIn(asset)) {
        if (allowed.containsKey(d.code)) {
          used.add('$asset: ${d.code}');
        } else {
          bad.add('$d');
        }
      }
    }
    expect(
      bad,
      isEmpty,
      reason: '这些除法的两边都只来自 uniform：商在 Dart 里算（f32Div）当 uniform 传进去\n${bad.join('\n')}',
    );
    final stale = [
      for (final e in _uniformDivisionAllowed.entries)
        for (final code in e.value.keys)
          if (!used.contains('${e.key}: $code')) '${e.key}: $code',
    ];
    expect(stale, isEmpty, reason: '白名单里这些行已经不存在，删掉：\n${stale.join('\n')}');
  });

  test('除法的扫描能分清常量、只依赖 uniform、逐像素（反例）', () {
    const src = '''
uniform vec2 uSize;
uniform float uA;
uniform sampler2D uTex;
const float K = 4.0;
out vec4 fragColor;

float perPixel(vec2 q, float s) { return q.x / s; }
float ratio(float a, float b) { return a / b; }
float safe(float x) { return max(x, 1.0); }

void main() {
    vec2 fc = FlutterFragCoord().xy;
    vec2 scale = uSize / K;
    float c = 1.0 / K;
    vec2 uv = fc / uSize;
    float n = float(int(uA) + 1);
    for (int i = 0; i < 4; i++) {
        float t = (float(i) + 0.5) / n;
        float a = texture(uTex, uv * t).r;
        c += a / uA;
    }
    float a = uA * 2.0;
    c += K / a;
    c /= uA;
    float d = uA;
    d /= K;
    float e = fc.x * uA / uSize.x;
    float g = (uA * 2.0) / safe(uSize.y) * fc.y;
    fragColor = vec4(perPixel(fc, uA), ratio(uA, uSize.x), c + d + scale.x, e + g);
}
''';
    expect(
      [for (final d in scanUniformDivisions('x.frag', src)) d.code],
      [
        'float ratio(float a, float b) { return a / b; }', // Parameters: every call passes only uniforms.
        'vec2 scale = uSize / K;', // Uniform / constant.
        'float t = (float(i) + 0.5) / n;', // Loop index / value computed from uniforms.
        'c += K / a;', // This `a` is the outer one, which depends only on uniforms, not the one that reads a texture in the loop.
        'd /= K;', // /=
        'float g = (uA * 2.0) / safe(uSize.y) * fc.y;', // The quotient depends only on uniforms and is multiplied by a per-pixel value afterwards.
      ],
      // Not reported: constant / constant (1.0 / K) and per-pixel / uniform (fc / uSize, a / uA, c
      // /= uA, fc.x * uA / uSize.x, q.x / s in perPixel).
    );
  });

  test('shader 的循环体里不拿循环偏移的 abs / max / 自乘当分支的条件', () {
    // The GPU compiler of some Adreno phones gets such a branch wrong without an error. Count from
    // 0 and leave with break, or compare the offset with both limits.
    final bad = <String>[];
    final files = Directory('assets/shaders').listSync(recursive: true).whereType<File>();
    for (final f in files) {
      final asset = f.path.replaceAll('\\', '/');
      if (!asset.endsWith('.frag')) continue;
      bad.addAll(scanLoopBranchesIn(asset).map((b) => '$b'));
    }
    expect(bad, isEmpty, reason: '循环里的这些条件含 abs( / max( / 自乘和循环变量：\n${bad.join('\n')}');
  });

  test('循环的扫描能分清对称函数的条件和单向的比较（反例）', () {
    const src = '''
uniform float uR;
uniform vec2 uGrid;
out vec4 fragColor;
void main() {
    vec2 cell = floor(FlutterFragCoord().xy);
    float s = 0.0;
    for (int j = -4; j <= 4; j++) {
        if (abs(float(j)) > uR) continue;
        float y = cell.y + float(j);
        if (y < 0.0 || y >= uGrid.y) continue;
        for (int i = 0; i <= 8; i++) {
            float d = float(i) - 4.0;
            if (max(d, -d) > uR) continue;
            if (d * d > uR * uR) continue;
            if (abs(d) <= uR) { s += 1.0; }
            if (d < -uR || d > uR) continue;
            if (float(i) > 2.0 * uR) break;
            if (abs(cell.x) > 3.0) s += 1.0;
            s += abs(d) * max(uR, 1.0);
        }
    }
    float e = abs(s);
    if (max(e, uR) > 1.0) e = 0.0;
    fragColor = vec4(e);
}
''';
    expect(
      [for (final b in scanLoopBranches('x.frag', src)) b.code],
      [
        'if (abs(float(j)) > uR)', // The loop variable itself.
        'if (max(d, -d) > uR)', // A local computed from the loop variable.
        'if (d * d > uR * uR)', // A square.
        'if (abs(d) <= uR)', // An if around the whole loop body counts too.
      ],
      // Not reported: two comparisons, a one-sided comparison with break, abs in a condition
      // without the loop variable, abs or max used only as a weight, and code outside loops.
    );
  });

  test('lib/ 里不用 scheduleTask', () {
    expect(_scan(_idleTask, everywhere: true), isEmpty);
  });

  test('lib/ 里的 DateTime.now() 只当时间戳用，逐处在白名单里；量间隔用 monotonicNow()', () {
    final hits = _scan(_wallClock, withLine: true, everywhere: true);
    final bad = <String>[];
    final used = <String>{};
    for (final e in hits.entries) {
      final allowed = _wallClockAllowed[e.key] ?? const {};
      for (final hit in e.value) {
        final key = allowed.keys.where(hit.contains).firstOrNull;
        if (key == null) {
          bad.add(hit);
        } else {
          used.add('${e.key}: $key');
        }
      }
    }
    expect(
      bad,
      isEmpty,
      reason:
          '量「过了多久」「到没到点」用 lib/utils/monotonic.dart 的 monotonicNow()；确实是时间戳的，'
          '列进 _wallClockAllowed 并写明用途\n${bad.join('\n')}',
    );
    final stale = [
      for (final e in _wallClockAllowed.entries)
        for (final key in e.value.keys)
          if (!used.contains('${e.key}: $key')) '${e.key}: $key',
    ];
    expect(stale, isEmpty, reason: '白名单里这些已经不存在，删掉：\n${stale.join('\n')}');
    // The monotonic clock itself does not read the system time.
    expect(File('lib/utils/monotonic.dart').readAsStringSync(), contains('Stopwatch()'));
    expect(hits.keys, isNot(contains('lib/utils/monotonic.dart')));
  });

  test('扫描本身能发现违例（反例）', () {
    expect(_wallClock.hasMatch('if (DateTime.now().difference(_last) > interval) {'), isTrue);
    expect(_wallClock.hasMatch('final t = DateTime.timestamp();'), isTrue);
    expect(_wallClock.hasMatch('final t = monotonicNow();'), isFalse);
    expect(_wallClock.hasMatch('DateTime.fromMillisecondsSinceEpoch(0)'), isFalse);
    expect(_idleTask.hasMatch('SchedulerBinding.instance.scheduleTask(f, Priority.idle);'), isTrue);
    expect(_highFilter.hasMatch('..filterQuality = ui.FilterQuality.high'), isTrue);
    expect(_slowCompositing.hasMatch('canvas.saveLayer(rect, paint);'), isTrue);
    expect(_slowCompositing.hasMatch('..blendMode = ui.BlendMode.lighten'), isTrue);
    expect(_slowCompositing.hasMatch('..blendMode = ui.BlendMode.colorDodge;'), isTrue);
    expect(_slowCompositing.hasMatch('..blendMode = ui.BlendMode.srcOver'), isFalse);
    expect(_slowCompositing.hasMatch('..blendMode = ui.BlendMode.dstOut'), isFalse);
    expect(_slowCompositing.hasMatch('..blendMode = ui.BlendMode.plus'), isFalse);
    expect(_highFilter.hasMatch('filterQuality: FilterQuality.low'), isFalse);
    expect(_geometryInverseShader.hasMatch('uniform float uK1;'), isTrue);
    expect(_halfPixel.hasMatch('final x = (i + 0.5) / w;'), isTrue);
    expect(_halfPixel.hasMatch('min: -0.5,'), isFalse);
    expect(_halfPixel.hasMatch('x * 0.55'), isFalse);
    expect(_rotate.hasMatch('canvas.rotate(a);'), isTrue);
    expect(_shaderCreation.hasMatch('final s = program.fragmentShader();'), isTrue);
    expect(_shaderCreation.hasMatch("FragmentProgram.fromAsset('a.frag')"), isTrue);
    expect(_codeLines('a + 0.5; // b - 0.5').single.contains('b'), isFalse);
  });
}
