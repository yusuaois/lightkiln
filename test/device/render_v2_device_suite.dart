// 新管线的设备测试入口：一次构建，在真机上跑新管线的绝对语义测试和一致性测试。
//
//   flutter run test/device/render_v2_device_suite.dart -d <android 设备>
//   flutter run test/device/render_v2_device_suite.dart -d <设备> --dart-define=SUITE=sampler,raster
//
// 凡是改动渲染的阶段，Android 验收都要在真机上跑这一组。flutter_tester 用的是 Skia，
// 一致性测试只是同一设备上两次渲染的自比较，两边错得一样时发现不了后端的问题；阶段 5c 之前漏掉的
// 两个 Impeller 问题（sampler 按名字绑定时对调、小数矩形 + 高级混合着色错位）都是这样漏掉的
// （docs/plan/03-architecture.md §3.5.14）。
//
// 文件名故意不以 _test.dart 结尾：`flutter test` 已经单独跑这些文件，这里不再重复。
// 设备上读不到主机的环境变量，对齐矩阵只跑日常的 96 种（E4PIX_FULL_MATRIX 在主机上用）。
//
// SUITE（逗号分隔，不给时全跑）：
//   sampler      sampler 绑定（坐标图，看 shader 读的是哪张图、哪个纹素）
//   raster       统一光栅化器（笔尖横截面、flow < 1 累积与 Dart 参考、笔画合成）；点很稀的笔画是连续的折线；
//                涂抹中每帧只重画脏矩形 ≡ 从头画（阶段 7 的能力回归，S11：片元的浮点、8 位的往返要在真机上确认）
//                很小的半径（0.1–4 个层像素）的斜线：面积、连续、粗的层上直接画与 L0 缩小的差；
//                带颜色门的光栅化对 Dart 的参照
//   retouch      修饰层语义（仿制链、依赖分段、历史画笔、层不透明度、污点修复选源）；修复的膜插值、
//                颜色模型（PS 式 + 色度限幅）、污点修复选源（就近、不压在瑕疵上）；膜的推那一步的 2×2 对 Dart 的参照
//   consistency  §3.1.6 ①②③（结构、同 LOD、跨 LOD）
//   alignment    对齐矩阵（日常 96 种）；geometry_warp 的取样（每轴 1 / 2 个点、双线性）对 Dart 的参照
//   crop         crop 契约的 v2 移植（像素画笔、SAM 种子 / 栅格、组合效应、半像素）
//   cache        渲染缓存（阶段 6 子步骤 g，TileCache + TileKeyer）：随机编辑序列每一步「带缓存的渲染 ≡ 冷渲染」
//                逐位相同；失效行为（画一笔、拖滑块、加修饰、改几何、降 LOD、蒙版显示……只重算该重算的，
//                结果与不带缓存的相同）；覆盖率接着画 = 从头画、从缓存的区域拼；缓存本身的预算和淘汰
//                （真机上默认开着 Android 的内存下限）
//   develop      调色的绝对语义：HSL 只作用于有颜色的像素、暗角在线性光里补偿、影调曲线（uniform 数组查表）
//                与 Dart 的 ToneCurve 逐像素相同；锐化只改亮度、过冲有上界、频率响应与核一致，两个 pass 逐步对 Dart 的
//                参照（3×3 晕边限制的循环在 2304FPN6DC 上要对着整数的参照核对，见 sharpen_reference_test）；降噪的三个 pass 同样
//                逐步对参照（denoise_reference_test）；颗粒在 LOD 1 / 2 上 ≡ L0 在足迹里的平均（同一台设备）；颜色降噪没有网格、
//                彩色边缘不渗、渐变上没有台阶（阶段 6 子步骤 e：新的 pass 把 16 / 12 位拆进 8 位通道，要在 Impeller
//                上确认写进去、读出来不变）
//   rasterApi    中间纹理的栅化方式：toImageSync 与 toImage 的结果逐字节相同、渲染后没有残留的 shader、
//                超过最大纹理边长时失败、最大纹理边长探测（阶段 6 子步骤 a）
//   seam         tile 接缝（阶段 6 子步骤 c / d）：按 tile 渲染与整层渲染逐位相同（warp 的输入区域、颗粒 /
//                解析蒙版的坐标、覆盖率、锐化的 halo；修饰层按区域的笔画补丁、补丁 / 膜的缓存）。Impeller 上
//                FlutterFragCoord 不是精确的像素中心，这一组只有在真机上才查得到
//   mask         蒙版显示：反相逐像素互补、提示透明度 = 0.35 × 覆盖率（ColorFilter.matrix 作用在
//                非预乘颜色上，要在 Impeller 上确认）、maskView = 实际作用的覆盖率；局部调整的蒙版在 local_apply
//                里当场折叠（阶段 6 子步骤 i：折叠 ≡ 逐个组件的定义、组件多时分组、处处为 0 的 tile 不执行并与
//                整层渲染逐位相同、改蒙版参数不重新 warp）；蒙版提示的 tile ≡ 整图的蒙版在那里的像素（7d）；
//                边缘感知的三个 pass 逐步对 Dart 的参照、tile ≡ 整层（7g：这一组必须在 2304FPN6DC 上过）；
//                恢复历史画面的 pass（history_apply.frag 的折叠、mix、量化）逐像素对 Dart 的参照
//   export       导出逐块渲染（阶段 6 子步骤 f）：逐块 ≡ 整图、导出 ≡ 预览（同一 LOD）逐位相同；分批不重复计算；
//                取消 / 失败后缓冲和图都已释放；输出超过最大纹理边长也能导出；水印 / 边框按块合成（块怎么分
//                结果都一样、画布超过最大纹理边长；原图对齐整像素：缩放 1.0 时照片区域与不带水印的导出逐位相同）
//   sched        调度（阶段 6 子步骤 h）：按帧限量（GpuPacer：真机上默认开着；积压上限调得很小时结果仍逐位相同、
//                记账和等待、没有泄漏）；预览区的调度（ViewportRenderNotifier）——不复用旧参数的结果（阶段 3 的回归
//                用例）、tile 的显示规则、基层的 LOD 和推迟、预加载、连续修改时按顺序出现；随机的编辑 / 缩放 / 平移
//                序列中途打断，静止后的画面 ≡ 冷渲染，没有泄漏的图句柄和没结束的任务
//   dither       8 位量化的抖动（阶段 6 子步骤 i）：没有改动的像素不变、随机取整的比例和均值、平滑渐变降噪后
//                提亮不出台阶、tile ≡ 整图 ≡ 导出的块、带缓存 ≡ 冷渲染（哈希在 Impeller 的片元精度下要在真机上确认）
//   live         实时会话（阶段 7b）：一笔分帧画，途中每帧 ≡「文档 + 这一笔的前缀」的冷渲染、提交前最后一帧 ≡ 提交后
//                从头渲染，逐位（画 / 擦 / 压力 / 不透明度 / 软硬笔尖；拉直、透视、镜头校正；L0–L2；tile 和基层）；
//                晋升之后渲染提交后的文档一个节点都不执行；放弃、撤销、涂抹中换视口。每帧的 pass 不等提交
//                （`toImageSync`），补丁叠在 tile 上——Impeller 上要在真机上确认
//   sr           全图超分的运行状态（取消、失败、排队：真实的 Isolate.spawn / kill，推理是假的）和内存保护
//                （估算超过可用内存时不开始、导出失败）；系统的可用内存在这台设备上读得到（Android：/proc/meminfo）
import 'package:flutter_test/flutter_test.dart';

import '../render/export/export_blocks_test.dart' as export_blocks;
import '../render/export/watermark_tiles_test.dart' as watermark_tiles;
import '../render/tile_cache_test.dart' as tile_cache;
import '../render/v2/alignment_matrix_test.dart' as alignment;
import '../render/v2/auto_mask_doc_test.dart' as auto_mask_doc;
import '../render/v2/auto_mask_gate_test.dart' as auto_mask_gate;
import '../render/v2/color_range_fold_test.dart' as color_range_fold;
import '../render/v2/consistency_test.dart' as consistency;
import '../render/v2/coverage_cache_test.dart' as coverage_cache;
import '../render/v2/crop_contract_v2_test.dart' as crop;
import '../render/v2/developed_sample_test.dart' as developed_sample;
import '../render/v2/denoise_from_full_test.dart' as denoise_from_full;
import '../render/v2/denoise_reference_test.dart' as denoise_reference;
import '../render/v2/denoise_test.dart' as denoise;
import '../render/v2/dither_test.dart' as dither;
import '../render/v2/gpu_pacer_test.dart' as gpu_pacer;
import '../render/v2/pressure_mapping_test.dart' as pressure_mapping;
import '../render/v2/pyramid_down_test.dart' as downsample;
import '../render/v2/source_level_yield_test.dart' as source_yield;
import '../render/v2/grain_reference_test.dart' as grain_reference;
import '../render/v2/heal_color_test.dart' as heal_color;
import '../render/v2/heal_membrane_test.dart' as heal_membrane;
import '../render/v2/heal_reference_test.dart' as heal_reference;
import '../render/v2/history_apply_reference_test.dart' as history_apply_reference;
import '../render/v2/history_restore_render_test.dart' as history_restore;
import '../render/v2/history_restore_cache_test.dart' as history_restore_cache;
import '../render/v2/hsl_saturation_weight_test.dart' as hsl;
import '../render/v2/live_accum_capability_test.dart' as live_accum;
import '../render/v2/live_cancel_test.dart' as live_cancel;
import '../render/v2/live_mask_session_test.dart' as live_mask_session;
import '../render/v2/live_session_test.dart' as live_session;
import '../render/v2/edge_refine_test.dart' as edge_refine;
import '../render/v2/mask_fold_test.dart' as mask_fold;
import '../render/v2/mask_hint_tiles_test.dart' as mask_hint_tiles;
import '../render/v2/mask_view_matches_effect_test.dart' as mask_effect;
import '../render/v2/mask_view_tint_test.dart' as mask_tint;
import '../render/v2/raster_api_equivalence_test.dart' as raster_api;
import '../render/v2/render_cache_random_test.dart' as cache_random;
import '../render/v2/retouch_region_test.dart' as retouch_region;
import '../render/v2/retouch_semantics_test.dart' as retouch;
import '../render/v2/sampler_binding_test.dart' as sampler;
import '../render/v2/scale_level_test.dart' as scale_level;
import '../render/v2/schedule_random_test.dart' as schedule_random;
import '../render/v2/sharpen_reference_test.dart' as sharpen_reference;
import '../render/v2/sharpen_test.dart' as sharpen;
import '../render/v2/small_radius_stroke_test.dart' as small_radius;
import '../render/v2/source_tiling_test.dart' as source_tiling;
import '../render/v2/sparse_stroke_continuity_test.dart' as sparse_stroke;
import '../render/v2/stroke_rasterizer_test.dart' as raster;
import '../render/v2/tile_invalidation_test.dart' as tile_invalidation;
import '../render/v2/tile_seam_test.dart' as seam;
import '../render/v2/tone_render_test.dart' as tone;
import '../render/v2/vignette_linear_test.dart' as vignette;
import '../render/v2/warp_reference_test.dart' as warp_reference;
import '../render/v2/wide_source_test.dart' as wide_source;
import '../retouch/spot_heal_search_test.dart' as spot_search;
import '../render/v2/spot_heal_region_search_test.dart' as spot_region;
import '../spot_heal_resolve_test.dart' as spot_resolve;
import '../spot_heal_snapshot_test.dart' as spot_snapshot;
import '../retouch/spot_heal_parallel_test.dart' as spot_parallel;
import '../retouch/spot_heal_worker_failure_test.dart' as spot_worker_failure;
import '../render/v2/spot_heal_layer_reuse_test.dart' as spot_layer;
import '../render/v2/spot_heal_whole_search_test.dart' as spot_whole;
import '../sr_service_test.dart' as sr_service;
import '../utils/system_memory_test.dart' as system_memory;
import '../viewport_live_stroke_test.dart' as viewport_live;
import '../viewport_render_state_test.dart' as viewport_tiles;
import '../viewport_sample_test.dart' as viewport_sample;
import '../viewport_scheduling_test.dart' as viewport_scheduling;

const _suite = String.fromEnvironment('SUITE');

const _groups = <String, void Function()>{
  'sampler': sampler.main,
  'raster': _raster,
  'retouch': _retouch,
  'consistency': _consistency,
  'alignment': _alignment,
  'crop': crop.main,
  'cache': _cache,
  'mask': _mask,
  'develop': _develop,
  'rasterApi': raster_api.main,
  'seam': _seam,
  'export': _export,
  'sched': _sched,
  'dither': dither.main,
  'live': _live,
  'sr': _sr,
  // 宽照片：横向放大 2 倍的画布、两个半边拼起来的纹素、整套修饰和实时会话
  'wide': wide_source.main,
};

void _live() {
  group('session', live_session.main);
  // 蒙版提示的会话按 tile；这一笔新建的局部调整也有会话（7d）
  group('maskSession', live_mask_session.main);
  // 任何时刻放弃：备料途中、晋升途中、update 停在另存上（Skia 的 GPU 后端上才是真的等待：`-d windows` 必须过）
  group('cancel', live_cancel.main);
  // 接进预览区调度之后：提前备、每帧、晋升换进画面、取消、撤销、途中改文档 / 视口、连着两笔、蒙版提示
  group('viewport', viewport_live.main);
}

void _sched() {
  group('pacer', gpu_pacer.main);
  group('tiles', viewport_tiles.main);
  group('scheduling', viewport_scheduling.main);
  // 取样：取的是看得见的那一层，途中换照片 / 预览区没了不出错
  group('sample', viewport_sample.main);
  group('random', schedule_random.main);
}

void _sr() {
  group('service', sr_service.main);
  group('systemMemory', system_memory.main);
}

void _export() {
  group('blocks', export_blocks.main);
  group('watermark', watermark_tiles.main);
}

void _consistency() {
  consistency.main();
  // 恢复历史画面：≡ 快照的画面、几何、蒙版处处为 0 的 tile、嵌套、执行器的其余入口
  group('historyRestore', history_restore.main);
}

void _alignment() {
  group('matrix', alignment.main);
  // 取样的循环（每轴 1 / 2 个点）和双线性插值逐像素对 Dart 的参照（手机的 GPU 编译器）
  group('warpReference', warp_reference.main);
}

void _develop() {
  group('hsl', hsl.main);
  group('vignette', vignette.main);
  group('tone', tone.main);
  group('sharpen', sharpen.main);
  // 两个 pass 逐步对 Dart 的参照、3×3 的循环对整数的最大 / 最小值（阶段 7a 之前的核查：手机的 GPU 编译器）
  group('sharpenReference', sharpen_reference.main);
  group('denoise', denoise.main);
  // 三个 pass 逐步对 Dart 的参照（f = 4 / 2 / 1；产品里窗口最大的循环，要在 2304FPN6DC 上对着独立的参照核对）
  group('denoiseReference', denoise_reference.main);
  // 颗粒的 n×n 循环：LOD 1 / 2 ≡ 同一台设备上 L0 在足迹里的平均（颗粒是噪声，设备之间本来就不同）
  group('grainReference', grain_reference.main);
}

void _retouch() {
  group('semantics', retouch.main);
  group('healMembrane', heal_membrane.main);
  group('healColor', heal_color.main);
  // 膜的推那一步（模式 3）的 2×2 循环对 Dart 的参照
  group('healReference', heal_reference.main);
  group('spotSearch', spot_search.main);
  // 阶段 7c：搜索只渲染笔画周围（读回的那一块 ≡ 整层渲染的同一块，选到的源点 ≡ 原来那条路）；源点的搜索和写回
  group('spotRegion', spot_region.main);
  group('spotResolve', spot_resolve.main);
  // 历史快照里还没有源点的污点修复：同一笔到处一个结果（写回、撤掉、只剩在快照里的照样搜）；导出 ≡ 预览
  group('spotSnapshot', spot_snapshot.main);
  // 打分分给几个 worker（真的 isolate、原生内存）≡ 6da6d55 的实现，逐位；照片那一组在设备上跳过
  group('spotParallel', spot_parallel.main);
  // 打分的一个 worker 出错退出：搜索带着错结束，不卡住
  group('spotWorkerFailure', spot_worker_failure.main);
  // 源点写回之后整层修饰结果 = 缓存里的一层 + 这一笔的补丁（合成 ≡ 冷渲染）；不满足条件时照常现算
  group('spotLayer', spot_layer.main);
  // 搜索要的那一块上按区域要现算大半的单元时走整层那条路：读回的字节 ≡ 按区域（层不透明度、两层、膜、历史画笔、降噪）
  group('spotWhole', spot_whole.main);
}

void _raster() {
  group('rasterizer', raster.main);
  group('sparse', sparse_stroke.main);
  group('liveAccum', live_accum.main);
  // 零点几到几个层像素的细线：面积、连续（笔尖曲线内边钳在 0 的那一段要在真机的片元精度下确认）
  group('smallRadius', small_radius.main);
  // 压力映射：逐点半径、逐点流量走累积，带压力的笔画的三条等价
  group('pressureMapping', pressure_mapping.main);
  // 带颜色门的光栅化：写进画布的值、接力的中间图对 Dart 的参照；门恒为 1 ≡ 不带门；tile、分块、接力的等价
  group('autoMaskGate', auto_mask_gate.main);
}

void _cache() {
  group('random', cache_random.main);
  group('invalidation', tile_invalidation.main);
  group('coverage', coverage_cache.main);
  group('tileCache', tile_cache.main);
  // 恢复历史画面：快照子图的中间结果、快照的画面的档、来源、位置、预加载、粗一层的备料
  group('historyRestore', history_restore_cache.main);
}

void _seam() {
  group('tiles', seam.main);
  group('retouchRegion', retouch_region.main);
  // 源图金字塔（阶段 6 子步骤 g）：逐级 2×2 缩小、源图分块、降噪从全尺寸的结果缩小
  group('downsample', downsample.main);
  // 规范层不是金字塔的一层时最后那一步缩放：按区域 ≡ 整层，与 Dart 参考最多差 1 级
  group('scaleLevel', scale_level.main);
  // 源图那一层：块之间让路 ≡ 没让路，m = 0 分块上传再拼 ≡ 整张上传（Impeller 上默认就分块）
  group('sourceYield', source_yield.main);
  group('sourceTiling', source_tiling.main);
  group('denoiseFromFull', denoise_from_full.main);
}

void _mask() {
  group('tint', mask_tint.main);
  group('effect', mask_effect.main);
  // 局部调整的 pass 合并（阶段 6 子步骤 i）：折叠 ≡ 定义、分组、处处为 0 的 tile 不执行
  group('fold', mask_fold.main);
  group('hintTiles', mask_hint_tiles.main);
  // 边缘感知：三个 pass 逐步对 Dart 的参照，tile ≡ 整层
  group('edgeRefine', edge_refine.main);
  group('autoMaskDoc', auto_mask_doc.main);
  // 恢复历史画面的 pass：折叠、mix、量化逐像素对 Dart 的参照
  group('historyApply', history_apply_reference.main);
  // 取样读的画面：一小块的平均 ≡ 整层上那几个像素的平均，刚渲染完就取时用得上缓存
  group('developedSample', developed_sample.main);
  // 颜色范围：蒙版逐像素对 Dart 里按定义算的参照，和别的组件叠在一起、出效果、按 tile、没取颜色时
  group('colorRange', color_range_fold.main);
}

void main() {
  final wanted = _suite.isEmpty ? _groups.keys.toSet() : _suite.split(',').map((s) => s.trim()).toSet();
  final unknown = wanted.difference(_groups.keys.toSet());
  if (unknown.isNotEmpty) {
    throw ArgumentError('SUITE 里有不认识的组：${unknown.join(', ')}（可选：${_groups.keys.join(', ')}）');
  }
  for (final e in _groups.entries) {
    if (wanted.contains(e.key)) group(e.key, e.value);
  }
}
