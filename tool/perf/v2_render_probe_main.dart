// 新管线的渲染耗时：同一张 RAW、同一份 S8 合成文档（迁移后的 v2 文档，DocRenderExecutor），渲染
// 「预览尺寸」和「全尺寸」，记耗时。阶段 5b 时这里还量旧管线（RenderExecutor）作对比，旧管线删除后
// 去掉（§3.5.17；当时的数字在 §3.5.12 / §3.5.14）。
//
//   flutter run --profile -d windows -t tool/perf/v2_render_probe_main.dart \
//     --dart-define=S8_SOURCE=<RAW> [--dart-define=V2P_N=clones,500,2000] [--dart-define=V2P_REPEAT=3]
//     [--dart-define=V2P_OUT=<结果文件>] [--dart-define=V2P_TONE=true] [--dart-define=V2P_EXPORT=neutral]
//
// 文档（tool/perf/synthetic_doc.dart，固定种子）：
//   neutral  空文档；
//   clones   只有 100 笔仿制（v1 是约 11k 个 spot_removal mark，S8「像素画笔的成本」那张表）；
//   <N>      N 条局部画笔笔画 + 100 笔仿制（S8 ① 的合成文档）。
// V2P_TONE=true 时每份文档再加上影调（全局：对比度 25、高光 −40、阴影 35、白色 10、黑色 15；每个局部调整：
// 对比度 20、阴影 20），量影调曲线查表（develop.frag / local_apply.frag 的 applyTone）的开销。
// V2P_EXPORT：哪些文档跑全尺寸（逗号分隔，默认全部）。Android 上带局部调整的文档做 24MP 全尺寸会被系统
// 按内存不足杀掉，手机上用 V2P_EXPORT=neutral。
// 尺寸：
//   预览  viewport 的输出 LOD 1 和 2（6024 宽的图是 3012 / 1506）；
//   全尺寸 export（LOD 0）。
// 每项先跑一次（冷，含 shader 首次使用和迁移后的第一次光栅化），再跑 V2P_REPEAT 次取中位数。
// 新管线每次都从全尺寸 S0 现降采样规范层（阶段 6 才有金字塔缓存），这部分算在耗时里。
//
// 输出：每行 `V2PERF|<json>`；全部结束后进程退出。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/persistence/migrations/v1_to_v2.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/render/gpu_warmup.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raw_to_ui_image.dart';

import 'synthetic_doc.dart';

const _source = String.fromEnvironment('S8_SOURCE');
const _ns = String.fromEnvironment('V2P_N', defaultValue: 'clones,500,2000');
const _repeat = int.fromEnvironment('V2P_REPEAT', defaultValue: 3);
const _tone = bool.fromEnvironment('V2P_TONE');
const _export = String.fromEnvironment('V2P_EXPORT');

/// [doc] 加上影调（见文件头）
EditDocument withTone(EditDocument doc) => doc.copyWith(
  develop: doc.develop.copyWith(contrast: 25, highlights: -40, shadows: 35, whites: 10, blacks: 15),
  locals: [
    for (final l in doc.locals)
      switch (l.effect) {
        ParamsEffect(:final params) => l.copyWith(
          effect: ParamsEffect(LocalParamValues({...params.values, 'contrast': 20, 'shadows': 20})),
        ),
        _ => l,
      },
  ],
);

/// 另把每行追加到这个文件（直接运行 profile 构建的 exe 时看不到 stdout）
const _outFile = String.fromEnvironment('V2P_OUT');

void out(Map<String, Object?> m) {
  final line = 'V2PERF|${jsonEncode(m)}';
  // ignore: avoid_print
  print(line);
  if (_outFile.isNotEmpty) {
    File(_outFile).writeAsStringSync('$line\n', mode: FileMode.append);
  }
}

/// 跑 1 次冷 + [_repeat] 次热，返回 (冷, 热中位数) 毫秒
Future<(int, int)> timed(Future<ui.Image> Function() run) async {
  final ms = <int>[];
  for (var i = 0; i <= _repeat; i++) {
    final sw = Stopwatch()..start();
    final img = await run();
    // 读回 1 个像素，确保 GPU 工作已完成（toImage 返回时 Skia 不一定已经执行完）
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    sw.stop();
    if (bd == null) throw StateError('读回失败');
    img.dispose();
    ms.add(sw.elapsedMilliseconds);
  }
  final hot = ms.sublist(1)..sort();
  return (ms.first, hot[hot.length ~/ 2]);
}

Future<void> probe() async {
  installGpuFrameHook();
  final shaders = await ShaderRegistry.load(ShaderId.all);
  if (shaders.failures.isNotEmpty) throw StateError('shader 加载失败：${shaders.failures}');
  final raw = await RawBridge.decodePreview(_source);
  final full = await rawToUiImage(raw, maxEdge: -1);
  final sw = full.width, sh = full.height;
  final info = SourceInfo(sw, sh, decoder: const SourceDecoder.libraw('0.22.0', Demosaic.ppg));
  final canon = CanonicalSource(full, info);
  out({'event': 'source', 'w': sw, 'h': sh});

  final labels = ['neutral', ..._ns.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty)];
  for (final label in labels) {
    final AdjustmentParams v1 = switch (label) {
      'neutral' => const AdjustmentParams(),
      'clones' => syntheticDocument(strokes: 0, srcW: sw, srcH: sh),
      _ => syntheticDocument(strokes: int.parse(label), srcW: sw, srcH: sh),
    };
    final json = {'version': kSidecarVersion, 'params': v1.toJson(), 'rating': 0, 'flag': 'none'};
    final migrateSw = Stopwatch()..start();
    final migrated = V1ToV2.toModel(json, info, const {}).document;
    final doc = _tone ? withTone(migrated) : migrated;
    migrateSw.stop();
    final marks = v1.brushMarks.values.fold<int>(0, (s, l) => s + l.length);
    final retouchStrokes = doc.retouch.layers.fold<int>(0, (s, l) => s + l.strokes.length);
    out({
      'event': 'doc',
      'doc': label,
      'tone': _tone,
      'v1Marks': marks,
      'v1Locals': v1.locals.length,
      'v2Locals': doc.locals.length,
      'v2RetouchStrokes': retouchStrokes,
      'migrateMs': migrateSw.elapsedMilliseconds,
    });

    Future<ui.Image> v2Render(DocPurpose p, int? k) async {
      final r = await DocRenderExecutor(
        shaders,
      ).render(DocRenderRequest(document: doc, purpose: p, source: canon, outputLod: k));
      return r.image;
    }

    for (final k in [1, 2]) {
      final (c, h) = await timed(() => v2Render(DocPurpose.viewport, k));
      out({'doc': label, 'pipeline': 'v2', 'size': 'viewport k=$k', 'coldMs': c, 'hotMs': h});
    }
    if (_export.isEmpty || _export.split(',').contains(label)) {
      final (c2, h2) = await timed(() => v2Render(DocPurpose.export, null));
      out({'doc': label, 'pipeline': 'v2', 'size': 'export k=0', 'coldMs': c2, 'hotMs': h2});
    }
  }
  out({'event': 'done', 'rssMB': ProcessInfo.maxRss >> 20});
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(child: Text('v2 render probe')),
    ),
  );
  // 第一帧之后再碰 GPU（与 app 相同）
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      await probe();
    } catch (e, st) {
      out({'event': 'error', 'error': '$e', 'stack': '$st'});
    }
    exit(0);
  });
}
