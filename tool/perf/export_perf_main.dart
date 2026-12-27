// Time and memory of exports. Real RAW files go through the export entry of the app
// (`Exporter.exportDocument`: full-size AHD decode → render → [watermark] → encode → write).
// Records the time of each stage and the peak RSS of the process, on Android also the lowest
// MemAvailable. It uses only the public export entry and its progress callback, so the same file
// runs in the worktree of a baseline.
//
//   fvm flutter run --profile -d <device> -t tool/perf/export_perf_main.dart \
//     --dart-define=EXPORT_SOURCES=<RAW>[;<RAW>…] [--dart-define=EXPORT_DOCS=neutral,ds,n100]
//     [--dart-define=EXPORT_FORMATS=jpeg,png] [--dart-define=EXPORT_WATERMARK=true]
//     [--dart-define=EXPORT_REPEAT=1] [--dart-define=EXPORT_OUT=<result file>]
//     [--dart-define=EXPORT_CONFIG=<json file>]
//
// EXPORT_CONFIG: when this file exists at startup, its sources / docs / formats / watermark /
// repeat replace the parameters above, so another configuration needs no new build. On a phone,
// build once with `flutter build apk --profile -t tool/perf/export_perf_main.dart
// --dart-define=EXPORT_CONFIG=/sdcard/Download/<…>.json`, then change the file, run `am start` and
// read the `EXP|` lines in logcat, without a flutter tool running on the host.
//
// Documents, all with identity geometry except sr:
//   neutral     empty document
//   ds          denoise 50 / 50 + sharpen 60 / 1.2
//   sr          super resolution 2×, cropped to the middle quarter of the area; renderMs includes
//               it
//   n<N>        synthetic document of synthetic_doc.dart: N local brush strokes (3 local
//               adjustments) + 100 clone strokes
//   n<N>@A      a stand-in for the child document of snapshot A / B / C of n<N>
//               (`syntheticSnapshot`, index 0, with `snapshotSubDocument`)
//   n<N>r<P>@A  n<N> with a real history restore of snapshot A / B / C, index 0
//               (`withHistoryRestore`): P = 100 covers the whole image, otherwise a circle in the
//               center with P % of the area; also records the time each request takes to prepare
//               child executions (subPrep)
//
// EXPORT_WATERMARK=true exports each item once more with the default watermark / border (blurred
// background). EXPORT_WM_ASPECT=9_16 sets the canvas aspect ratio of the watermark to 9:16, where a
// large landscape photo exceeds the maximum texture edge. PNG results also have the output size
// (outW / outH, from the file header). RSS is recorded again 2 seconds after each export
// (rssAfterMB); a steady rise means that something is not released.
//
// Each item runs once cold and then EXPORT_REPEAT times. A stage starts when its name first appears
// in the progress callback, and rendering ends at the manifest callback, before encoding. Each
// result is a line `EXP|<json>`, and the process exits at the end.
//
// On Android, start the watchdog on the host first (tool/perf/android_watchdog.ps1). As a second
// protection, an item does not start while MemAvailable is below [_startMb], and it is cancelled
// and recorded as aborted when MemAvailable falls below [_abortMb]. This cannot replace the
// watchdog, because an export only stops between stages and render nodes.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart' show CropBox;
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/persistence/migrations/v1_to_v2.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/gpu_warmup.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/services/image/source_probe.dart';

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

/// Reads the configuration file (see the top of the file), which replaces the compile-time
/// parameters.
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

/// Width and height from the PNG header (bytes 16–24, IHDR).
Map<String, int> _pngSize(File file) {
  final raf = file.openSync();
  try {
    final head = ByteData.sublistView(raf.readSync(24));
    return {'outW': head.getUint32(16), 'outH': head.getUint32(20)};
  } finally {
    raf.closeSync();
  }
}

/// Waits at most 20 seconds for memory to rise above [_startMb].
///
/// Textures released by the previous item take a few frames to be reclaimed.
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
  if (shaders.failures.isNotEmpty) throw StateError('failed to load shaders: ${shaders.failures}');
  final outDir = Directory.systemTemp.createTempSync('lightkiln_export_perf_');
  final libraw = SourceProbe.librawVersion();
  // Time each request with a history restore takes to prepare child executions: synchronous and
  // total microseconds, and whether it reads the snapshot picture.
  final subPrep = <List<Object>>[];
  final traced = installExecTrace(subRuns: (sync, total, subs, used) => subPrep.add([sync, total, used ? 1 : 0]));

  for (final path in _sources.split(';').where((s) => s.trim().isNotEmpty)) {
    final meta = await RawBridge.readMetadata(path);
    final info = meta.rawSourceInfo(librawVersion: libraw, demosaic: Demosaic.ahd);
    if (info == null) {
      out({'event': 'error', 'source': path, 'error': 'cannot read the size of the source'});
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
              failure = 'MemAvailable $before MB < $_startMb, not started';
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
            // Stage name → time of its first appearance, in milliseconds.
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
              failure = 'MemAvailable < $_abortMb MB during export, cancelled (lowest $minMem MB, ${t.elapsedMilliseconds} ms, stages ${stages.keys.join(' → ')})';
            } catch (e) {
              failure = '$e (${t.elapsedMilliseconds} ms, stages ${stages.keys.join(' → ')})';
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
  // Touch the GPU only after the first frame, as the app does.
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      await probe();
    } catch (e, st) {
      out({'event': 'error', 'error': '$e', 'stack': '$st'});
    }
    exit(0);
  });
}
