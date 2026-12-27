import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../core/document/document.dart';
import '../core/geometry/vec.dart';
import '../core/models/lens_correction_params.dart';
import '../core/registry/registry.dart';
import 'gpu_limits.dart';
import 'graph/intermediate_format.dart';
import 'graph/shader_registry.dart';
import 'graph/v2/doc_executor.dart';
import 'graph/v2/doc_purposes.dart';
import 'source_pixels.dart';

const _src = SourceInfo(64, 64);

Stroke _stroke(String id) => Stroke(
  id: NodeId(id),
  radius: 12,
  hardness: 0.6,
  points: StrokePoints.fromVecs(const [Vec2(16, 20), Vec2(44, 40)]),
);

RetouchStroke _retouch(String id, String tool, ToolData data) => RetouchStroke(
  stroke: _stroke(id),
  toolId: tool,
  toolVersion: 1,
  data: data,
);

/// Minimal documents for the warmup. Together they contain every node type that has a shader.
final List<(String, EditDocument)> _warmupDocs = [
  ('develop', const EditDocument(source: _src, develop: DevelopParams(exposure: 0.1))),
  (
    'denoise+sharpen',
    const EditDocument(
      source: _src,
      develop: DevelopParams(denoiseLuma: 10, denoiseColor: 10, sharpenAmount: 10),
    ),
  ),
  (
    'geometryWarp',
    const EditDocument(
      source: _src,
      geometry: DocumentGeometry(
        lens: LensCorrectionParams(
          distortionEnabled: true,
          distortionK1: 0.01,
          vignettingEnabled: true,
          vignettingK1: 0.1,
        ),
      ),
    ),
  ),
  (
    'locals',
    EditDocument(
      source: _src,
      locals: [
        LocalAdjustment(
          id: const NodeId('l_warmup'),
          components: [
            BrushComponent(id: const NodeId('c_wb'), strokes: [_stroke('s_wb')]),
            const LinearGradientComponent(
              id: NodeId('c_wl'),
              op: MaskOp.intersect,
              start: Vec2(0, 0),
              end: Vec2(64, 64),
            ),
            const RadialGradientComponent(
              id: NodeId('c_wr'),
              op: MaskOp.subtract,
              center: Vec2(32, 32),
              rx: 10,
              ry: 8,
            ),
            const LuminanceRangeComponent(
              id: NodeId('c_wm'),
              curve: LumPresetCurve(LumPreset.midtones),
            ),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 0.1})),
        ),
      ],
    ),
  ),
  (
    'retouch',
    EditDocument(
      source: _src,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_warmup'),
            strokes: [
              _retouch('s_wc', 'clone', const OffsetToolData(Vec2(6, 0))),
              _retouch('s_wh', 'heal', const OffsetToolData(Vec2(0, 6))),
            ],
          ),
        ],
      ),
    ),
  ),
];

/// History restore: a snapshot's sub-graph and history_apply.frag.
final (String, EditDocument) _historyRestoreWarmup = (
  'historyRestore',
  EditDocument(
    source: _src,
    locals: [
      LocalAdjustment(
        id: const NodeId('l_warmup_h'),
        components: [
          BrushComponent(id: const NodeId('c_whr'), strokes: [_stroke('s_whr')]),
        ],
        effect: const HistoryRestoreEffect(NodeId('h_warmup')),
      ),
    ],
    snapshots: {
      const NodeId('h_warmup'): HistorySnapshot(
        label: '',
        at: DateTime.utc(2000),
        fromRevision: 0,
        develop: const DevelopParams(exposure: 0.1),
      ),
    },
  ),
);

/// Makes rendering request a frame after it cuts a chain of textures, so that released ones are
/// reclaimed ([requestFrameForGpuCleanup]). Called once at startup.
void installGpuFrameHook() {
  requestFrameForGpuCleanup = () => SchedulerBinding.instance.scheduleFrame();
}

/// Builds the warmup tasks, one per minimal document, each rendered at 64×64 by the real executor.
///
/// They read [sample], or with [wide] a wide image, which other versions of the shaders draw
/// ([ShaderId.wide]).
///
/// A node whose shader did not load fails here and is only logged; real renders throw
/// [ShaderNotReady].
List<(String, Future<void> Function())> buildWarmupTasks({
  required ShaderRegistry shaders,
  required ui.Image sample,
  bool wide = false,
}) {
  final executor = DocRenderExecutor(shaders);
  Future<void> render(EditDocument doc, {DocPurpose purpose = DocPurpose.viewport, NodeId? maskLocal}) async {
    final pixels = wide ? _widePixels() : null;
    try {
      final r = await executor.render(
        DocRenderRequest(
          document: doc,
          purpose: purpose,
          maskLocal: maskLocal,
          source: pixels == null ? CanonicalSource(sample, doc.source) : CanonicalSource.fromPixels(pixels, doc.source),
          outputLod: 0,
        ),
      );
      await _settled(r);
    } finally {
      pixels?.release();
    }
  }

  return [
    // Render targets are checked against this limit later.
    ('gpuLimits', () async => GpuLimits.probe()),
    for (final (name, doc) in [..._warmupDocs, _historyRestoreWarmup]) (name, () => render(doc)),
    // mask_compose.frag runs only when a mask is drawn as an image.
    (
      'maskView',
      () {
        final doc = _warmupDocs.firstWhere((d) => d.$1 == 'locals').$2;
        return render(doc, purpose: DocPurpose.maskView, maskLocal: doc.locals.first.id);
      },
    ),
  ];
}

/// Returns a white wide image of the size of [_src].
SourcePixels _widePixels() {
  final bytes = Uint8List(_src.width * _src.height * 8);
  return SourcePixels.copyOf(bytes..fillRange(0, bytes.length, 255), _src.width, _src.height, wide: true);
}

/// Waits for the raster thread, which compiles the shaders. Small passes may still be queued when
/// the executor returns.
Future<void> _settled(DocRenderResult r) async {
  try {
    await settlePass(r.image);
  } finally {
    r.dispose();
  }
}

/// The warmups that ran in this process or are running: for wide-range photos (true) and for all
/// others.
final _warmups = <bool>{};

/// Resets the warmup for tests.
@visibleForTesting
void debugResetWarmup() => _warmups.clear();

/// Delay before asking again while the app is busy.
const Duration _kWarmupPoll = Duration(milliseconds: 40);

/// Runs the warmup tasks one by one, each only when [idle] says that nothing is being painted,
/// dragged or rendered.
///
/// It must not wait for frames: a still picture has none, and the remaining tasks would then
/// compile shaders during the first frames of the user's next action.
///
/// Runs once per process, and once more for [wide]. Disposes [sample] when it finishes or stops
/// early.
Future<void> runWarmupChain(
  List<(String, Future<void> Function())> tasks,
  ui.Image sample, {
  required bool Function() isMounted,
  required bool Function() idle,
  bool wide = false,
}) async {
  if (!_warmups.add(wide)) {
    sample.dispose();
    return;
  }
  var done = false;
  try {
    for (final (i, (name, task)) in tasks.indexed) {
      while (isMounted() && !idle()) {
        await Future<void>.delayed(_kWarmupPoll);
      }
      if (!isMounted()) return;
      debugPrint('[Warmup] ${wide ? 'wide ' : ''}$name (${i + 1}/${tasks.length})');
      try {
        await task();
      } catch (e) {
        debugPrint('[Warmup] $name failed: $e');
      }
    }
    done = true;
  } finally {
    if (!done) _warmups.remove(wide);
    sample.dispose();
  }
}
