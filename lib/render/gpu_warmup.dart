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
import 'graph/v2/doc_graph.dart';
import 'graph/v2/doc_purposes.dart';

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

/// 预热用的最小文档：每种带 shader 的节点（§3.1.6 节点表）至少在一份里出现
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

/// 恢复历史画面：快照的子图和 `history_apply.frag`。只在它进渲染图时预热（[DocGraphBuilder.historyRestoreEnabled]）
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

/// app 启动时调用一次：渲染切断一条中间纹理的链之后请求出一帧，让已经释放的纹理真正被回收
/// （[requestFrameForGpuCleanup]）
void installGpuFrameHook() {
  requestFrameForGpuCleanup = () => SchedulerBinding.instance.scheduleFrame();
}

/// 按节点类型构建有序预热任务：每份最小文档经新管线的执行器在 64×64 上真实执行一次
/// （与真实渲染同一条代码）。shader 没加载成功的节点照常失败、只打日志（真正渲染时会以
/// [ShaderNotReady] 失败）
List<(String, Future<void> Function())> buildWarmupTasks({
  required ShaderRegistry shaders,
  required ui.Image sample,
}) {
  final executor = DocRenderExecutor(shaders);
  return [
    // 最大纹理边长（dart:ui 没有查询接口，建几张 1 像素高的图探测）：之后分配渲染目标时按它检查
    ('gpuLimits', () async => GpuLimits.probe()),
    for (final (name, doc) in [..._warmupDocs, if (DocGraphBuilder.historyRestoreEnabled) _historyRestoreWarmup])
      (
        name,
        () async {
          final r = await executor.render(
            DocRenderRequest(
              document: doc,
              purpose: DocPurpose.viewport,
              source: CanonicalSource(sample, doc.source),
              outputLod: 0,
            ),
          );
          r.dispose();
        },
      ),
    // 蒙版显示：`mask_compose.frag` 只在把蒙版画成图时用（6i 起出效果时蒙版在 local_apply 里折叠）
    (
      'maskView',
      () async {
        final doc = _warmupDocs.firstWhere((d) => d.$1 == 'locals').$2;
        final r = await executor.render(
          DocRenderRequest(
            document: doc,
            purpose: DocPurpose.maskView,
            maskLocal: doc.locals.first.id,
            source: CanonicalSource(sample, doc.source),
            outputLod: 0,
          ),
        );
        r.dispose();
      },
    ),
  ];
}

/// Session 级守卫——整个 app 生命周期内只预热一次
bool _warmupDone = false;
bool _warmupRunning = false;

/// 递归 addPostFrameCallback 链——每帧执行一个任务，与 UI 光栅化错开
/// [devClone] 在链完成或提前终止时由内部 dispose
void runWarmupChain(
  List<(String, Future<void> Function())> tasks,
  ui.Image devClone, {
  required bool Function() isMounted,
  void Function()? onComplete,
}) {
  if (_warmupDone || _warmupRunning) {
    devClone.dispose();
    onComplete?.call();
    return;
  }
  _warmupRunning = true;
  _step(tasks, 0, devClone, isMounted: isMounted, onComplete: onComplete);
}

void _step(
  List<(String, Future<void> Function())> tasks,
  int index,
  ui.Image devClone, {
  required bool Function() isMounted,
  void Function()? onComplete,
}) {
  if (!isMounted()) {
    devClone.dispose();
    _warmupRunning = false;
    onComplete?.call();
    return;
  }
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    if (!isMounted()) {
      devClone.dispose();
      _warmupRunning = false;
      onComplete?.call();
      return;
    }
    if (index >= tasks.length) {
      devClone.dispose();
      _warmupDone = true;
      _warmupRunning = false;
      onComplete?.call();
      return;
    }
    final (name, task) = tasks[index];
    try {
      debugPrint('[Warmup] $name (${index + 1}/${tasks.length})');
      await task();
    } catch (e) {
      debugPrint('[Warmup] $name failed: $e');
    }
    _step(
      tasks,
      index + 1,
      devClone,
      isMounted: isMounted,
      onComplete: onComplete,
    );
  });
}
