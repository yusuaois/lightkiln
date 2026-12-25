// 导出的耗时和内存：真实的 RAW 走 app 的导出入口（Exporter.exportDocument：全尺寸 AHD 解码 → 渲染 →
// [水印] → 编码 → 写文件），记各阶段耗时、进程 RSS 的峰值，Android 上另记 MemAvailable 的最小值。
// 只用导出的公开入口和进度回调，所以同一份文件可以放进基线的 worktree 里跑（阶段 6 子步骤 f 的对比就是这样做的）。
//
//   fvm flutter run --profile -d <设备> -t tool/perf/export_perf_main.dart \
//     --dart-define=EXPORT_SOURCES=<RAW>[;<RAW>…] [--dart-define=EXPORT_DOCS=neutral,ds,n100]
//     [--dart-define=EXPORT_FORMATS=jpeg,png] [--dart-define=EXPORT_WATERMARK=true]
//     [--dart-define=EXPORT_REPEAT=1] [--dart-define=EXPORT_OUT=<结果文件>]
//     [--dart-define=EXPORT_CONFIG=<json 文件>]
//
// EXPORT_CONFIG：启动时读这个文件（存在的话），里面的 sources / docs / formats / watermark / repeat 代替上面的
// 参数。手机上换一组配置不用重新构建：`flutter build apk --profile -t tool/perf/export_perf_main.dart
// --dart-define=EXPORT_CONFIG=/sdcard/Download/<…>.json` 构建一次，之后改文件、`am start`、看 logcat 里的 `EXP|` 行；
// 测量期间主机不用跑 flutter 工具。
//
// 文档（除了 sr，几何都是恒等）：
//   neutral  空文档；
//   ds       降噪 50 / 50 + 锐化 60 / 1.2；
//   sr       超分 2 倍，裁到中间四分之一的面积（整幅太慢）；renderMs 里含超分；
//   n<N>     tool/perf/synthetic_doc.dart 的合成文档：N 条局部画笔笔画（3 个局部调整）+ 100 笔仿制；
//   n<N>@A   n<N> 的快照 A / B / C（synthetic_doc.dart 的 syntheticSnapshot，第 0 次）的快照子文档的代理（snapshotSubDocument）。
//   n<N>r<P>@A  n<N> 里真放一个恢复历史画面，引用快照 A / B / C 的第 0 次（synthetic_doc.dart 的 withHistoryRestore）：
//            P = 100 蒙版盖满整幅，否则是画面正中一个面积占 P % 的圆。结果里另记每个请求准备子执行状态的时间（subPrep）。
// EXPORT_WATERMARK=true：每项再带默认的水印 / 边框（模糊背景）导出一次。EXPORT_WM_ASPECT=9_16：水印的画布比例用 9:16
// （横图配竖长的画布，画布的高超过图宽的 1.78 倍：45MP 以上时超过 16384，用来验证输出超过最大纹理边长）。
// PNG 的结果里另记输出的宽高（outW / outH，读文件头）。每次导出之后等 2 秒再记一次 RSS（rssAfterMB）：一次比一次高就是有没还的。
// 每项先跑一次（冷），再跑 EXPORT_REPEAT 次。阶段的起点取自进度回调里阶段名第一次出现的时刻，渲染的终点是清单
// 回调（编码之前）。输出每行 `EXP|<json>`；全部结束后进程退出。
//
// Android：跑之前先开主机侧看门狗（tool/perf/android_watchdog.ps1）。这里另有一道保护：MemAvailable 低于
// [_startMb] 时不开始下一项，导出中低于 [_abortMb] 时取消这一项并记为 aborted（阶段之间、渲染的节点之间才能
// 停下来，所以不能代替看门狗）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart' show CropBox;
import 'package:e4pix/core/models/watermark_config.dart';
import 'package:e4pix/native/raw_bridge.dart';
import 'package:e4pix/persistence/migrations/v1_to_v2.dart';
import 'package:e4pix/persistence/sidecar_envelope.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/gpu_warmup.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/services/image/source_probe.dart';

import 'exec_trace.dart';
import 'synthetic_doc.dart';

var _sources = const String.fromEnvironment('EXPORT_SOURCES');
var _docs = const String.fromEnvironment('EXPORT_DOCS', defaultValue: 'neutral,ds,n100');
var _formats = const String.fromEnvironment('EXPORT_FORMATS', defaultValue: 'jpeg');
var _watermark = const bool.fromEnvironment('EXPORT_WATERMARK');
const _wmAspect = String.fromEnvironment('EXPORT_WM_ASPECT');
var _repeat = const int.fromEnvironment('EXPORT_REPEAT', defaultValue: 1);
const _outFile = String.fromEnvironment('EXPORT_OUT');
const _config = String.fromEnvironment('EXPORT_CONFIG');

/// 运行时的配置文件（见文件头）代替编译时的参数
void _readConfig() {
  if (_config.isEmpty) return;
  final file = File(_config);
  if (!file.existsSync()) return;
  final m = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  _sources = m['sources'] as String? ?? _sources;
  _docs = m['docs'] as String? ?? _docs;
  _formats = m['formats'] as String? ?? _formats;
  _watermark = m['watermark'] as bool? ?? _watermark;
  _repeat = m['repeat'] as int? ?? _repeat;
  out({'event': 'config', ...m});
}

const _startMb = int.fromEnvironment('EXPORT_START_MB', defaultValue: 3300);
const _abortMb = int.fromEnvironment('EXPORT_ABORT_MB', defaultValue: 2200);

void out(Map<String, Object?> m) {
  final line = 'EXP|${jsonEncode(m)}';
  // ignore: avoid_print
  print(line);
  if (_outFile.isNotEmpty) File(_outFile).writeAsStringSync('$line\n', mode: FileMode.append);
}

int? _memAvailMb() {
  if (!Platform.isAndroid) return null;
  final m = RegExp(r'MemAvailable:\s+(\d+)').firstMatch(File('/proc/meminfo').readAsStringSync());
  return m == null ? null : int.parse(m.group(1)!) >> 10;
}

/// PNG 文件头里的宽高（IHDR：第 16–24 字节）
Map<String, int> _pngSize(File file) {
  final raf = file.openSync();
  try {
    final head = ByteData.sublistView(raf.readSync(24));
    return {'outW': head.getUint32(16), 'outH': head.getUint32(20)};
  } finally {
    raf.closeSync();
  }
}

/// 等内存回到 [_startMb] 以上（上一项释放的纹理要过几帧才真正回收），最多等 20 秒
Future<int?> _waitForMemory() async {
  int? m;
  for (var i = 0; i < 40; i++) {
    await SchedulerBinding.instance.endOfFrame;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    SchedulerBinding.instance.scheduleFrame();
    m = _memAvailMb();
    if (m == null || m >= _startMb) return m;
  }
  return m;
}

Future<void> probe() async {
  _readConfig();
  installGpuFrameHook();
  final shaders = await ShaderRegistry.load(ShaderId.all);
  if (shaders.failures.isNotEmpty) throw StateError('shader 加载失败：${shaders.failures}');
  final outDir = Directory.systemTemp.createTempSync('e4pix_export_perf_');
  final libraw = SourceProbe.librawVersion();
  // 每个带恢复历史画面的请求准备子执行状态的时间：同步的、全部的微秒，读没读快照的画面
  final subPrep = <List<Object>>[];
  final traced = installExecTrace(subRuns: (sync, total, subs, used) => subPrep.add([sync, total, used ? 1 : 0]));

  for (final path in _sources.split(';').where((s) => s.trim().isNotEmpty)) {
    final meta = await RawBridge.readMetadata(path);
    final info = meta.rawSourceInfo(librawVersion: libraw, demosaic: Demosaic.ahd);
    if (info == null) {
      out({'event': 'error', 'source': path, 'error': '读不到源图尺寸'});
      continue;
    }
    final name = path.split(RegExp(r'[\\/]')).last;
    out({
      'event': 'source',
      'source': name,
      'w': info.width,
      'h': info.height,
      'mp': (info.width * info.height / 1e6).round(),
      'fileMB': File(path).lengthSync() >> 20,
    });

    EditDocument docOf(String label) {
      final restore = RegExp(r'^(n\d+)r(\d+)@([abc])$', caseSensitive: false).firstMatch(label);
      if (restore != null) {
        final cur = docOf(restore.group(1)!);
        final kind = SyntheticSnapshotKind.values.byName(restore.group(3)!.toLowerCase());
        final cover = int.parse(restore.group(2)!) / 100;
        return withHistoryRestore(cur, syntheticSnapshot(cur, kind, 0), 'h_export', cover: cover);
      }
      final at = label.indexOf('@');
      if (at > 0) {
        final cur = docOf(label.substring(0, at));
        final kind = SyntheticSnapshotKind.values.byName(label.substring(at + 1).toLowerCase());
        return snapshotSubDocument(cur, syntheticSnapshot(cur, kind, 0), 'export');
      }
      if (label == 'neutral') return EditDocument(source: info);
      if (label == 'ds') {
        return EditDocument(
          source: info,
          develop: const DevelopParams(denoiseLuma: 50, denoiseColor: 50, sharpenAmount: 60, sharpenRadius: 1.2),
        );
      }
      if (label == 'sr') {
        return EditDocument(
          source: info,
          geometry: const DocumentGeometry(crop: CropBox(x: 0.25, y: 0.25, width: 0.5, height: 0.5)),
          output: const OutputParams(srEnabled: true),
        );
      }
      final v1 = syntheticDocument(strokes: int.parse(label.substring(1)), srcW: info.width, srcH: info.height);
      final json = {'version': kSidecarVersion, 'params': v1.toJson(), 'rating': 0, 'flag': 'none'};
      return V1ToV2.toModel(json, info, const {}).document;
    }

    for (final label in _docs.split(',')) {
      final doc = docOf(label);
      for (final fmt in _formats.split(',')) {
        final format = fmt == 'png' ? ExportFormat.png : ExportFormat.jpeg;
        for (final wm in [false, if (_watermark) true]) {
          final runs = <Map<String, Object?>>[];
          String? failure;
          for (var i = 0; i <= _repeat && failure == null; i++) {
            final before = await _waitForMemory();
            if (before != null && before < _startMb) {
              failure = 'MemAvailable $before MB < $_startMb，不开始';
              break;
            }
            var minMem = before ?? 0, maxRss = ProcessInfo.currentRss, abort = false;
            final sampler = Timer.periodic(const Duration(milliseconds: 100), (_) {
              final m = _memAvailMb();
              if (m != null) {
                minMem = math.min(minMem, m);
                if (m < _abortMb) abort = true;
              }
              maxRss = math.max(maxRss, ProcessInfo.currentRss);
            });
            // 阶段名 → 第一次出现的时刻（毫秒）
            final stages = <String, int>{};
            final wallStart = DateTime.now().millisecondsSinceEpoch;
            final sp0 = subPrep.length;
            final t = Stopwatch()..start();
            try {
              final file = await Exporter.exportDocument(
                inputPath: path,
                outputDir: outDir.path,
                filenameTemplate: 'out_${label}_$i',
                seq: 0,
                format: format,
                shaders: shaders,
                document: doc,
                onProgress: (_, stage) => stages.putIfAbsent(stage, () => t.elapsedMilliseconds),
                onManifest: (_) => stages['encode'] = t.elapsedMilliseconds,
                isCancelled: () => abort,
                watermarkConfig: !wm
                    ? null
                    : _wmAspect == '9_16'
                    ? const WatermarkConfig(enabled: true, canvasAspectRatio: CanvasAspectRatio.ratio9_16)
                    : const WatermarkConfig(enabled: true),
              );
              t.stop();
              final total = t.elapsedMilliseconds;
              int at(String key) => stages[key] ?? -1;
              final convert = at('exportTransformingColorSpace'), render = at('exportRenderingImage');
              final watermark = at('exportWatermarkBorder'), encode = at('encode'), write = at('writingFile');
              runs.add({
                'totalMs': total,
                'decodeMs': convert,
                'convertMs': render - convert,
                'renderMs': (watermark >= 0 ? watermark : encode) - render,
                if (watermark >= 0) 'watermarkMs': encode - watermark,
                'encodeMs': write - encode,
                'writeMs': total - write,
                'fileMB': double.parse((file.lengthSync() / (1 << 20)).toStringAsFixed(1)),
                if (format == ExportFormat.png) ..._pngSize(file),
                'rssMaxMB': maxRss >> 20,
                'memBeforeMB': ?before,
                if (before != null) 'memMinMB': minMem,
                'wallStart': wallStart,
                'wallEnd': DateTime.now().millisecondsSinceEpoch,
                if (traced && subPrep.length > sp0) 'subPrep': subPrep.sublist(sp0),
              });
              file.deleteSync();
              await Future<void>.delayed(const Duration(seconds: 2));
              runs.last['rssAfterMB'] = ProcessInfo.currentRss >> 20;
            } on ExportCancelledException {
              failure = '导出中 MemAvailable < $_abortMb MB，已取消（最低 $minMem MB，${t.elapsedMilliseconds} ms，阶段 ${stages.keys.join(' → ')}）';
            } catch (e) {
              failure = '$e（${t.elapsedMilliseconds} ms，阶段 ${stages.keys.join(' → ')}）';
            } finally {
              sampler.cancel();
            }
          }
          out({
            'source': name,
            'doc': label,
            'format': fmt,
            'watermark': wm,
            'failed': ?failure,
            'runs': runs,
          });
        }
      }
    }
  }
  outDir.deleteSync(recursive: true);
  out({'event': 'done', 'rssMB': ProcessInfo.maxRss >> 20, 'memMB': _memAvailMb()});
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const Directionality(textDirection: TextDirection.ltr, child: Center(child: Text('export perf'))));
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
