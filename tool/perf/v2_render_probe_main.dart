// Render time of a RAW with the synthetic documents (migrated to v2, DocRenderExecutor) at preview
// size and at full size.
//
//   flutter run --profile -d windows -t tool/perf/v2_render_probe_main.dart \
//     --dart-define=S8_SOURCE=<RAW> [--dart-define=V2P_N=clones,500,2000]
//     [--dart-define=V2P_REPEAT=3]
//     [--dart-define=V2P_OUT=<result file>] [--dart-define=V2P_TONE=true]
//     [--dart-define=V2P_EXPORT=neutral]
//
// Documents (tool/perf/synthetic_doc.dart, fixed seed):
//   neutral  empty document
//   clones   only 100 clone strokes
//   <N>      N local brush strokes + 100 clone strokes
//
// V2P_TONE=true adds tone settings to every document (global: contrast 25, highlights −40, shadows
// 35, whites 10, blacks 15; each local adjustment: contrast 20, shadows 20), to measure the cost of
// the tone curve table (applyTone in develop.frag / local_apply.frag).
//
// V2P_EXPORT lists the documents to render at full size, separated by commas (all by default). On
// Android the system may kill the process for lack of memory when a document with local adjustments
// renders at 24 MP, so use V2P_EXPORT=neutral on phones.
//
// Sizes:
//   preview    viewport at output LOD 1 and 2
//   full size  export (LOD 0)
//
// Every item runs once cold (including the first use of shaders and the first rasterization after
// the migration), then V2P_REPEAT times for the median. The canonical layer is downsampled from
// full-size S0 every time, which is included in the time.
//
// Each result is a line `V2PERF|<json>`, and the process exits at the end.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/native/raw_bridge.dart';
import 'package:lightkiln/persistence/migrations/v1_to_v2.dart';
import 'package:lightkiln/persistence/sidecar_envelope.dart';
import 'package:lightkiln/render/gpu_warmup.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/raw_to_ui_image.dart';

import 'synthetic_doc.dart';

const _source = String.fromEnvironment('S8_SOURCE');
const _ns = String.fromEnvironment('V2P_N', defaultValue: 'clones,500,2000');
const _repeat = int.fromEnvironment('V2P_REPEAT', defaultValue: 3);
const _tone = bool.fromEnvironment('V2P_TONE');
const _export = String.fromEnvironment('V2P_EXPORT');

/// Adds tone settings to [doc] (see the top of the file).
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

/// File to append every line to, because stdout is not visible when the exe of a profile build runs
/// directly.
const _outFile = String.fromEnvironment('V2P_OUT');

void out(Map<String, Object?> m) {
  final line = 'V2PERF|${jsonEncode(m)}';
  // ignore: avoid_print
  print(line);
  if (_outFile.isNotEmpty) {
    File(_outFile).writeAsStringSync('$line\n', mode: FileMode.append);
  }
}

/// Runs once cold and [_repeat] times warm. Returns (cold, median of warm) in ms.
Future<(int, int)> timed(Future<ui.Image> Function() run) async {
  final ms = <int>[];
  for (var i = 0; i <= _repeat; i++) {
    final sw = Stopwatch()..start();
    final img = await run();
    // Read back 1 pixel to make sure that the GPU is done, as Skia may not have finished when
    // toImage returns.
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    sw.stop();
    if (bd == null) throw StateError('readback failed');
    img.dispose();
    ms.add(sw.elapsedMilliseconds);
  }
  final hot = ms.sublist(1)..sort();
  return (ms.first, hot[hot.length ~/ 2]);
}

Future<void> probe() async {
  installGpuFrameHook();
  final shaders = await ShaderRegistry.load(ShaderId.all);
  if (shaders.failures.isNotEmpty) throw StateError('failed to load shaders: ${shaders.failures}');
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
