// 污点修复搜索各段时间的垫片（阶段 7c 第三个会话）。
//
// 性能脚本（`s7_brush_scenarios.dart` 的 `s7SpotStroke`）经这个文件读「每一次搜索各段花了多久」，这样同一份脚本在
// 不带打点的产品代码上也能编译：换的只是这个文件。
//
//   - 这一版（主目录）：读产品代码自己记的 `DocRenderExecutor.debugSpotSearches`（搜索只渲染笔画周围、打分在 isolate
//     里；每次搜索一条）。
//   - 基线（9919a64，搜索还在每个渲染的开头）没有这个记录：基线树里这个文件是返回空列表的桩；量基线各段时用的
//     那一版读临时的打点（补丁在 `docs/plan/spikes/probes/7c/spot_a_instrument.patch`，里面也有那一版垫片）。
//
// 接口：每一次**做完的**搜索一条，按做完的先后。键：
//   `t0Us` / `t1Us`      开始 / 做完的时刻（`dart:developer` 的 `Timeline.now`，微秒；脚本换成相对松手的毫秒）
//   `frameW` / `frameH`  搜索的 frame（像素）
//   `radius`             这一笔的半径（C 像素）
//   `strokesBelow`       这一笔下面的修饰笔画数
//   `renderMs`           搜索用的那张图的渲染（含交出去之前等 GPU 做完；Skia 上还含另存成独立的图的那一次读回）
//   `readbackMs`         读回（`toByteData`；新代码只读搜索要的那一块，`windowW` × `windowH`）
//   `scoreMs`            打分（`searchSpotHealOffset`；新代码在 isolate 里，含来回传像素）
//   `activeAtStart`      开始时还有几次搜索在进行（并发的请求各搜各的）
//   `found`              搜到了没有
// 其余的键原样进结果
import 'package:e4pix/render/graph/v2/doc_executor.dart';

List<Map<String, Object?>> spotSearchProbe() =>
    // ignore: invalid_use_of_visible_for_testing_member
    List.of(DocRenderExecutor.debugSpotSearches);

/// 源点写回之后整层修饰结果是不是「缓存里的一层 + 这一笔的补丁」（`DocRenderExecutor.debugSpotLayerReuses`：
/// `direct` 补丁直接画在那一层上 / 按区域现算，`ms`，`patchesComputed`，`layer`）。基线里是返回空列表的桩
List<Map<String, Object?>> spotLayerProbe() =>
    // ignore: invalid_use_of_visible_for_testing_member
    List.of(DocRenderExecutor.debugSpotLayerReuses);

/// 污点修复打分用几个 worker（`"spotWorkers"`）。基线没有这个开关，桩
void setSpotWorkers(int n) => DocRenderExecutor.spotScoreWorkers = n;

/// `"spotOneLevel"`：污点修复搜索用的源图层只留最近的一个（`DocRenderExecutor.spotKeepOneSearchLevel`，默认开）。
/// 基线里是空函数
void setSpotKeepOneSearchLevel(bool on) => DocRenderExecutor.spotKeepOneSearchLevel = on;

/// `"spotWholeLayer": false / true`：污点修复的搜索强制按区域 / 整层（`DocRenderExecutor.debugSpotWholeLayer`；不给 = 按规则）。
/// 基线里是空函数
void setSpotWholeLayer(bool? whole) =>
    // ignore: invalid_use_of_visible_for_testing_member
    DocRenderExecutor.debugSpotWholeLayer = whole;
