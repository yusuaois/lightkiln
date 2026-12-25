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

/// 恢复历史画面：快照的子图和 `history_apply.frag`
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
    for (final (name, doc) in [..._warmupDocs, _historyRestoreWarmup])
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
          await _settled(r);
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
        await _settled(r);
      },
    ),
  ];
}

/// 等栅格线程把这一份做完（着色器在那里编译）：小的 pass 不逐个等，执行器返回时它们可能还排着
Future<void> _settled(DocRenderResult r) async {
  try {
    await settlePass(r.image);
  } finally {
    r.dispose();
  }
}

/// Session 级守卫——整个 app 生命周期内只预热一次
bool _warmupDone = false;
bool _warmupRunning = false;

/// 测试：当作还没有预热过
@visibleForTesting
void debugResetWarmup() => _warmupDone = _warmupRunning = false;

/// 还没空下来时，隔多久再问一次
const Duration _kWarmupPoll = Duration(milliseconds: 40);

/// 一份一份预热：每一份等 [idle]（没有人在画、在拖，画面也都出来了）才做，栅格线程做完了才看下一份。
///
/// **自己往下走，不靠帧推着**：排在「下一帧之后」做的话，画面静止之后没有帧，剩下的几份会留到用户动手的头几帧里，
/// 而一份在 Windows 上要编译几百毫秒的着色器，那几帧就停住那么久。
///
/// [sample] 做完、提前停下时在这里释放
Future<void> runWarmupChain(
  List<(String, Future<void> Function())> tasks,
  ui.Image sample, {
  required bool Function() isMounted,
  required bool Function() idle,
}) async {
  if (_warmupDone || _warmupRunning) {
    sample.dispose();
    return;
  }
  _warmupRunning = true;
  try {
    for (final (i, (name, task)) in tasks.indexed) {
      while (isMounted() && !idle()) {
        await Future<void>.delayed(_kWarmupPoll);
      }
      if (!isMounted()) return;
      debugPrint('[Warmup] $name (${i + 1}/${tasks.length})');
      try {
        await task();
      } catch (e) {
        debugPrint('[Warmup] $name failed: $e');
      }
    }
    _warmupDone = true;
  } finally {
    sample.dispose();
    _warmupRunning = false;
  }
}
