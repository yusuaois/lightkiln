// 架构测试（第一版，阶段 3）：扫描 lib/ 的源码，在几何模块（lib/core/geometry/）之外
// 禁止手写坐标换算。见 docs 草稿 §3.1.3「禁止的写法」。
//
// 1. 像素中心只在 RasterFrame / pixelCenter 里写：其他地方不允许出现「± 0.5」的算式；
// 2. 不允许用 canvas.rotate / Matrix4.rotateZ 旋转图像内容（Canvas 矩阵从 GeometryChain 取）；
// 3. 旧的换算函数（CropParams.inverseMap / outputToSourceNorm / forwardToOutputNorm、
//    screenToSourceNorm、canvasApplyCrop、drawSourceImageCropped）随旧管线删除（5c 收尾），
//    lib/ 里不允许再出现；单应求解只在几何模块。
// 4. 渲染图（阶段 4）：shader 只从 ShaderRegistry 取，develop uniform 只在一处写；
//    pubspec.yaml 的 `flutter: shaders:` 与 ShaderId.all 一一对应；每个 shader 声明的 float
//    uniform 个数与 .frag 一致（引擎的 uniform 缓冲不清零，注册表按这个数整块写 0，见 S1）。
//
// 5. 文档模型 v2（阶段 5a）：编解码器写出的每个字段，要么参与内容指纹，要么列在
//    renderIrrelevant 里（逐字段改动后比较指纹，见 helpers/codec_field_audit.dart）。
//
// 6. 新管线（阶段 5b）：渲染节点只用 FilterQuality.none / low 采样（§3.5.10）；几何逆只在
//    geometry_warp.frag 里（它的牛顿次数与 Dart 的 kWarpNewtonIterations 相同）；shader 按名字
//    绑定，shaderUniformNames 与 .frag 的声明逐一对应（develop / denoise / sharpen 从 shader 审计 S3 起
//    也按名字，表里是全部 shader）。
//
// 7. 阶段 6 子步骤 b：渲染节点不用高级混合（lighten / darken / screen / multiply / …）和 saveLayer。
//    Impeller 上高级混合每次 draw 0.9–3.9 ms、每个 saveLayer 约 6 ms（S10）；需要的合成在 shader
//    里做，画布上只用 Porter-Duff 混合（srcOver / dstOut / src / plus …）。
//
// 现有的例外列在白名单里，按文件记数量：新增文件或数量变多时失败；数量变少时也失败，
// 提示把白名单收紧（白名单只能逐步变小）。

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

/// 「± 0.5」算式：前面是操作数（标识符、右括号、右方括号），后面不是更多数字
final _halfPixel = RegExp(r'[\w)\]]\s*[+-]\s*0\.5(?![\d])');

/// 旋转图像内容
final _rotate = RegExp(r'\bcanvas\.rotate\(|\.rotateZ\(');

/// 旧换算函数：调用或定义
final _shimCall = RegExp(
  r'\b(inverseMap|outputToSourceNorm|outputToSourceOffset|forwardToOutputNorm|'
  r'screenToSourceNorm|sourceToScreenNorm|sourceRadiusToScreen|canvasApplyCrop|'
  r'drawSourceImageCropped)\(',
);

/// 单应求解
final _homography = RegExp(r'\b(solveHomography|computeInverseHomography8x8)\(');

/// 「± 0.5」白名单（阶段 3 时的存量）
const _halfPixelAllowed = <String, int>{
  // SAM 输入缩放、mask 回采样里的像素中心（阶段 5b 改走 samGuide + RasterFrame）
  'lib/services/local/sam_session.dart': 8,
  // HDR 合成（与编辑几何无关的独立工具）
  'lib/services/hdr/hdr_fusion_service.dart': 2,
  // 直方图柱宽补缝（UI 绘制，不是坐标换算）
  'lib/widgets/develop/histogram_panel.dart': 2,
  // AI 调色提示词文本里的「+0.5 EV」（字符串，不是代码）
  'lib/services/ai/ai_color_service.dart': 1,
};

/// 旋转白名单
const _rotateAllowed = <String, int>{
  // 裁剪旋钮上的角度指示线（UI 图标，不是图像内容）
  'lib/widgets/preview/crop_overlay.dart': 1,
};

/// 旧换算函数只允许出现在定义它们的 shim 文件里（5c 收尾时连同 shim 一起删除，现在一个都不允许）
const _shimFiles = <String>{};

/// 单应求解只允许在几何模块（旧管线 shader 矩阵的 shim 随旧管线删除）
const _homographyFiles = <String>{};

/// 加载 / 创建 shader：只在注册表里
final _shaderCreation = RegExp(r'\bFragmentProgram\.fromAsset\(|\.fragmentShader\(\)');
const _shaderCreationFiles = {'lib/render/graph/shader_registry.dart'};

/// develop.frag 的 uniform 只在一处写：定义 `applyDocDevelopUniforms` 的文件和唯一的调用者
/// （新管线的 develop 节点）。这条规则原来守的是旧管线的 `applyDevelopUniforms`（只许 develop_uniforms
/// 和旧 develop 节点调用），旧函数在 5c 收尾时删除，规则迁到新函数上（§3.5.18）：白名单里的
/// doc_executor.dart 是新函数的调用者，对应原来的旧 develop 节点，不是新增的例外
final _developUniforms = RegExp(r'\bapplyDocDevelopUniforms\(');
const _developUniformFiles = {
  'lib/render/develop_uniforms.dart',
  'lib/render/graph/v2/doc_executor.dart',
};

/// 渲染节点的采样档位（§3.5.10）：medium / high 在 Skia 和 Impeller 上语义不同，Impeller 上 high
/// 让同一次渲染不可重复。Flutter 的 paintImage 不写就是 medium。扫描 lib/render/ 和 lib/retouch/
final _highFilter = RegExp(r'FilterQuality\.(medium|high)\b|\bpaintImage\(');
const _filterScanDirs = ['lib/render/', 'lib/retouch/'];
const _highFilterAllowed = <String, int>{
  // 导出阶段的水印 / 边框合成：不属于渲染图，在 SR 之后把最终图缩放进边框；背景图和两千像素宽的 Logo 照预览的画法
  'lib/render/export/watermark_exporter.dart': 3,
};

/// 高级混合和 saveLayer（阶段 6 子步骤 b，S10）。扫描 lib/render/ 和 lib/retouch/。
/// 高级混合 = Porter-Duff 之外的混合模式：Impeller 上要先把目标读成纹理，在 shader 里混合
final _slowCompositing = RegExp(
  r'\bsaveLayer\(|BlendMode\.(lighten|darken|screen|multiply|overlay|colorDodge|colorBurn|hardLight|'
  r'softLight|difference|exclusion|hue|saturation|color|luminosity)\b',
);
const _slowCompositingAllowed = <String, int>{
  // 导出阶段的水印背景模糊：不属于渲染图，每次导出一次
  'lib/render/export/watermark_exporter.dart': 1,
};

/// 几何逆：只有 geometry_warp.frag 可以有镜头多项式 / 单应逆的 uniform
final _geometryInverseShader = RegExp(r'\b(uK1|uInvHomography|uRowW|NEWTON_ITERATIONS)\b');
const _geometryInverseShaders = {
  'assets/shaders/core/geometry_warp.frag',
};

/// shader 里「两个操作数都只来自 uniform」的除法里允许留着的（阶段 6 审查的收尾，第 13 项；扫描见
/// helpers/shader_division_scan.dart）：键是那一行代码，值是为什么可以留。别的一律在 Dart 里算好
/// （`lib/render/float32.dart`：两个变量相除用 `f32Div`，除以字面常量用 `f32DivByConst`）当 uniform 传进去——
/// GPU 上的除法不是精确舍入的，主机的软件光栅化器又把「除以常量」编译成「乘以倒数」：留在 shader 里，各个后端
/// 算出来的不是同一个数
const _uniformDivisionAllowed = <String, Map<String, String>>{
  'assets/shaders/develop.frag': {
    // 颗粒的格子尺寸随输出高度缩放：参考高度 ÷ 1000（字面常量）。挪到 Dart 的两种算法都量过，各在一台设备上超过
    // 「像照片的源图上 0.5% 的像素」的界限，所以留在 shader 里，等决定：按精确舍入的商（f32Div），Windows GPU 上
    // 带颗粒的照片 0.95% 的像素差 1 级（手机 0.12%），主机上也有像素变；按乘以倒数（f32DivByConst，主机上不变），
    // 手机上 0.52%（Windows 0.05%）。两台 GPU 对「除以常量」的做法不一样，没有一个数能同时对上它们
    'float cellPx = max(uGrainSize * sizeRatio * CELL * (max(uGrainRefHeight, 1.0) / REF), 0.5);':
        '挪到 Dart 的两种算法各在一台设备上超过界限（Windows 0.95% / 手机 0.52% 的像素差 1 级），没有改',
  },
  'assets/shaders/raster/dab_coverage.frag': {
    // 线段的方向（归一化）。一次 draw 有 8 块 × 32 个点，每段的方向再占一个 vec2 就是 512 个 float，
    // 加上现有的 1360 个超过 uniform 块的上限（1552）。差一个末位的后果也不放大：它只乘「像素到线段端点」
    // 的偏移（至多是一组线段的外包），与 io.x / io.y 比较的两处，被比较的函数在分界上是连续的
    'vec2 dir = ab / len;': '方向放不进 uniform 块；误差不乘层的坐标',
    // 读 uPrev 的纹理坐标的钳位范围（半个纹素）。uPrev 按最近邻读、与画布 1:1：坐标落在纹素中心，
    // 离纹素的边半个纹素；除法差一个末位是 size·2^-24 个纹素（size ≤ 16384：不到千分之一）
    'vec2 uv = clamp((p - uPrevRect.xy) / size, 0.5 / size, 1.0 - 0.5 / size);': '只做最近邻取样的纹理坐标',
  },
  // 带颜色门的那一份是 dab_coverage.frag 加上门：这两行与它相同，理由相同
  'assets/shaders/raster/dab_coverage_gated.frag': {
    'vec2 dir = ab / len;': '方向放不进 uniform 块；误差不乘层的坐标',
    'vec2 uv = clamp((p - uPrevRect.xy) / size, 0.5 / size, 1.0 - 0.5 / size);': '只做最近邻取样的纹理坐标',
  },
};

/// 等动画停下来再跑的任务。Riverpod 总留着一个等下一帧的回调，在 Flutter 看来动画一直没停：优先级低于动画的任务
/// 永远轮不到，应用闲着也不停地去问
final _idleTask = RegExp(r'\bscheduleTask\(');

/// 读系统时间
final _wallClock = RegExp(r'\bDateTime\.(now|timestamp)\(\)');

/// lib/ 里读系统时间（`DateTime.now()`）的每一处：只能当**时间戳**用——写进文件、放进 id / 文件名、在界面上显示
/// 「几点」「多久以前」。量「过了多久」「到没到点」（节流、防抖、宽限期、超时）一律用 `lib/utils/monotonic.dart`
/// 的 `monotonicNow()`：系统时间会被改（用户调时间、换时区、NTP 往回校），按它记的「上一次是什么时候」在时间
/// 往回调之后一直成立（阶段 6 审查的收尾：调度器的宽限期、缓存的内存读数、拖动时的节流、缩略图的节流都出过
/// 这个毛病）。键是那一行里的一段代码，值是它的用途；新加的 `DateTime.now()` 要么换成单调时钟，要么列进来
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

/// 不参与渲染的能力探针 shader（S1），只给 test/shader_capability_test.dart 用
const _probeShaders = {'assets/shaders/probe/shader_capability_probe.frag'};

/// pubspec.yaml 里 `flutter: shaders:` 列表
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

/// .frag 里声明的全部 uniform 名（含 sampler）
List<String> _declaredUniformNames(String asset) {
  final decl = RegExp(r'^\s*uniform\s+\w+\s+(\w+)\s*(?:\[\d+\])?\s*;');
  return [
    for (final line in _codeLines(File(asset).readAsStringSync()))
      if (decl.firstMatch(line) case final m?) m.group(1)!,
  ];
}

/// .frag 里声明的 float uniform 个数（数组按元素展开，sampler 不算）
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

/// 去掉注释后的源码行（块注释内的行整行忽略）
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

/// [withLine]：每一处给出整行代码（去掉首尾空白），不只是匹配到的那一段。[everywhere]：几何模块也扫
/// （默认跳过：前几条规则管的是「几何模块之外」）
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

/// 白名单按数量核对：多了失败，少了提示收紧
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
    // renderIrrelevant 里的每一项都真的出现在编码里（没有过时的条目）
    final missing = renderIrrelevantEntries().difference(r.changed.keys.toSet());
    expect(missing, isEmpty, reason: '编码里没有这些键：$missing');
    // 每种对象都被检查到了，字段数不是空的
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
    // 每块自己存 32 个点、8 组
    expect(array('uPts'), kStrokeChunksPerDraw * kStrokeChunkPoints);
    expect(array('uGroups'), kStrokeChunksPerDraw * constant('CHUNK_GROUPS'));
    expect(array('uChunkBox'), kStrokeChunksPerDraw);
    expect(array('uChunk'), kStrokeChunksPerDraw);
    // 带颜色门的那一份：一次 draw 的块数有自己的常量，别的布局与 dab_coverage.frag 相同；参照色每块 8 个 vec4、多一个不读的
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
    // impellerc 对 runtime stage（Vulkan）的 uniform 缓冲有 6208 字节的上限，超过时编译失败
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
    // dart:ui 的 getImageSampler(name) 在 Impeller（Vulkan）上给出的下标不是声明顺序，引擎却按声明
    // 顺序绑定（named_uniforms.dart 的说明），所以下标只能来自这张表，lib/ 里不能用 getImageSampler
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
    // 折叠里用的是那一段里的函数，自己不再写一份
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
    // 明亮度范围、颜色范围在折叠里求值：没有单独的 shader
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
    // 幅度：±(0.5 − 1/64) 级；三个通道同一个抖动值；哈希不用 sin
    expect(ref, contains('(1.0 - 1.0 / 32.0)'));
    expect(ref, contains('float ditherNoise(vec2 pixel)'));
    expect(ref, isNot(contains('sin(')));
    for (final asset in assets) {
      final src = File(asset).readAsStringSync().replaceAll('\r\n', '\n');
      expect(block(src, asset), ref, reason: asset);
      expect(src, contains(RegExp(r'^uniform vec4\s+uDither;', multiLine: true)), reason: asset);
      // 写图像的那个出口经过 quantize8 / quantize8Near（公共段、宏之外用到一次）
      final outside = src.replaceFirst(ref, '').replaceAll(RegExp('^#define .*', multiLine: true), '');
      expect(RegExp(r'quantize8(Near)?\(').allMatches(outside).length, 1, reason: asset);
    }
    // 别的 shader 不抖动（覆盖率、蒙版、锐化、修饰工具、16 位拆字节的中间图）
    for (final id in ShaderId.v2) {
      if (assets.contains(id.asset)) continue;
      expect(File(id.asset).readAsStringSync(), isNot(contains('ditherNoise(')), reason: id.asset);
    }
  });

  test('渲染缓存的键是 64 位的内容键，不用 Object.hash（阶段 6 子步骤 g）', () {
    // Dart 的 Object.hash 只有 29 位：缓存里条目多，撞上就是静默显示错的内容。键一律经 contentKey /
    // retouchKey（FNV-1a 64 位）。这几个文件里的 Object.hash 只能出现在 hashCode 里（Map / Set 用）
    const files = [
      'lib/render/tiles/tile_key.dart',
      'lib/render/tiles/tile_cache.dart',
      'lib/retouch/retouch_plan.dart',
      // 执行器放进缓存的键都来自 TileKeyer / RetouchPlan / contentKey，不直接拿节点的 fp（Object.hash）当键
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
    // 字段审计在 test/render/v2/tile_key_test.dart：用的是和上面指纹审计同一套遍历
    final audit = File('test/render/v2/tile_key_test.dart').readAsStringSync();
    expect(audit.contains('auditCodecFields('), isTrue);
  });

  test('shader 里没有只依赖 uniform 的除法：在 Dart 里算好传进去（阶段 6 审查的收尾，第 13 项）', () {
    // GPU 上的 a / b 不是精确舍入的（手机的 Adreno、开发机的 Windows GPU 上像 a·rcp(b)）；主机的软件光栅化器
    // 是精确的，所以主机上的渲染测试测不到，只能在这里从源码上拦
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
        'float ratio(float a, float b) { return a / b; }', // 参数：所有调用处都只传 uniform
        'vec2 scale = uSize / K;', // uniform ÷ 常量
        'float t = (float(i) + 0.5) / n;', // 循环下标 ÷ 由 uniform 算出来的量
        'c += K / a;', // 这个 a 是外面一层的（只依赖 uniform），不是循环里读纹理的那个
        'd /= K;', // /=
        'float g = (uA * 2.0) / safe(uSize.y) * fc.y;', // 商只依赖 uniform，之后才乘逐像素的量
      ],
      // 不报的：常量 ÷ 常量（1.0 / K）；逐像素 ÷ uniform（fc / uSize、a / uA、c /= uA、fc.x * uA / uSize.x、
      // perPixel 里的 q.x / s）
    );
  });

  test('shader 的循环体里不拿循环偏移的 abs / max / 自乘当分支的条件', () {
    // 2304FPN6DC 的 GPU 编译器会把这种分支算错、不报错；窗口用「从 0 数、break 结束」或者对偏移的两个比较来限定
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
        'if (abs(float(j)) > uR)', // 循环变量本身
        'if (max(d, -d) > uR)', // 由循环变量算出来的局部变量
        'if (d * d > uR * uR)', // 自乘
        'if (abs(d) <= uR)', // 包住循环体的 if 也一样
      ],
      // 不报的：两个比较、单向比较配 break、条件里的 abs 与循环变量无关、abs / max 只当权重、循环外面的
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
    // 单调时钟自己不读系统时间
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
