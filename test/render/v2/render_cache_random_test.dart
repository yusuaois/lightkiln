// 渲染缓存的随机测试（阶段 6 子步骤 g）：对一份文档做随机的编辑序列，每一步都断言
// **带缓存的渲染 ≡ 不带缓存的冷渲染（逐位）**。键算错一处就是「显示旧的内容」，最难靠看发现，所以用这个兜。
//
// 每一步随机做一件事：
//   调色（曝光 / 对比 / 高光 / 阴影 / 白 / 黑 / 饱和 / 自然饱和 / 色温 / 色调 / HSL / 曲线 / 颗粒）、降噪、锐化；
//   局部画笔：画一笔、擦掉一笔、改最后一笔；局部调整：新建（画笔 / 线性 / 径向 / 明亮度范围 / 栅格）、删除、
//   改数量 / 反相 / 参数 / 开关、改组件的运算 / 不透明度 / 开关、拖渐变的手柄；
//   修饰：加仿制 / 修复 / 污点修复（含还没有源点的）/ 历史画笔、删一笔、改偏移、层的不透明度和开关、存快照；
//   几何：裁剪、拉直、旋转 90°、翻转、透视、镜头（畸变 / 色差 / 暗角）；
//   撤销 / 重做（回到历史里的任何一份文档）；缩放（换 LOD）、平移（换可见的 tile）。
// 然后用同一个带缓存的执行器（缓存跨步骤留着）渲染当前可见的 tile，隔几步再渲染一次整图预览、一次蒙版显示
// （它们与 tile 共用同一个缓存），与新的、不带缓存的执行器逐位比较。
//
// 种子固定（失败时报种子、第几步、做了什么，能原样重放）。有的种子把缓存的预算设得很小（不断淘汰），
// 有的模拟 Android 的内存下限（缓存不让变大 / 被清空）。
// 步数：RANDOM_STEPS（默认 90）× 4 个种子；主机、Windows GPU、手机（设备套件的 cache 组）都跑。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/retouch_tools.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/random_session.dart';
import '../../helpers/render_helpers.dart';

const int _w = 480, _h = 320;
const int _steps = int.fromEnvironment('RANDOM_STEPS', defaultValue: 90);

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    source = CanonicalSource(image, sourceOf(_w, _h));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  EditDocument start() {
    final d = sampleDocs(_w, _h)['locals']!;
    return d.copyWith(
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_c0', [const Vec2(120, 90), const Vec2(150, 110)], radius: 12),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(90, 40)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// [make]：这个种子用的缓存；[memory]：每一步之后系统的「可用内存」（模拟 Android 的硬下限）
  Future<void> session(int seed, {required TileCache Function(RandomEditSession s, int? Function() avail) make}) async {
    final s = RandomEditSession(seed, start(), w: _w, h: _h);
    int? avail;
    final cache = make(s, () => avail);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final plain = DocRenderExecutor(shaders);
    var tilesCompared = 0, wholes = 0, masks = 0;

    String where(int i) => '种子 $seed，第 $i 步（${s.log.isEmpty ? '开始' : s.log.last}）\n最近的操作：${s.log.skip(math.max(0, s.log.length - 12)).join(' → ')}';

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor e, List<TileId> ids, {bool transient = false}) async {
      final images = <TileId, ui.Image>{};
      await e.renderTiles(
        DocRenderRequest(
          document: s.doc,
          purpose: DocPurpose.viewport,
          source: source,
          outputLod: s.lod,
          transient: transient,
        ),
        ids,
        (id, img) => images[id] = img,
      );
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<void> whole(int i, DocPurpose purpose, {NodeId? mask, int lod = 1}) async {
      final r = DocRenderRequest(document: s.doc, purpose: purpose, source: source, outputLod: lod, maskLocal: mask);
      final a = await ex.render(r);
      final b = await plain.render(r);
      try {
        expect(listEquals(await _pixels(a.image), await _pixels(b.image)), isTrue, reason: '${purpose.name} 整图：${where(i)}');
      } finally {
        a.dispose();
        b.dispose();
      }
    }

    for (var i = 0; i <= _steps; i++) {
      if (i > 0) s.step();
      // 模拟内存：偶尔掉到「不让变大」「清空」以下，再恢复
      avail = switch (s.rnd.nextInt(12)) {
        0 => 1800 << 20,
        1 => 1200 << 20,
        _ => 6000 << 20,
      };
      cache.debugForgetMemoryReading();

      final ids = s.visible();
      // 拖动途中的渲染（transient）与正式的渲染像素可以不同（带降噪时前者在这一层上直接降噪，后者从全尺寸的
      // 结果缩小而来）：冷渲染要用同一个请求
      final dragging = s.rnd.nextInt(5) == 0;
      final a = await tiles(ex, ids, transient: dragging);
      final b = await tiles(plain, ids, transient: dragging);
      expect(a.keys.toSet(), ids.toSet(), reason: where(i));
      for (final id in ids) {
        tilesCompared++;
        if (!listEquals(a[id], b[id])) {
          fail('tile $id（LOD ${s.lod}）带缓存的渲染与冷渲染不同：${where(i)}');
        }
      }
      if (i % 4 == 0) {
        wholes++;
        await whole(i, DocPurpose.viewport, lod: 1 + s.rnd.nextInt(2));
      }
      if (i % 5 == 0) {
        // 蒙版显示：图里有蒙版的局部调整（刚新建、还没生效的也能看）
        final shown = [
          for (final l in s.editableLocals)
            if (DocGraphBuilder.build(s.doc, maskLocal: l.id).maskEnd.containsKey(l.id)) l.id,
        ];
        if (shown.isNotEmpty) {
          masks++;
          await whole(i, DocPurpose.maskView, mask: s.pick(shown));
        }
      }
    }
    // ignore: avoid_print
    print(
      '种子 $seed：$_steps 步，比了 $tilesCompared 个 tile、$wholes 次整图、$masks 次蒙版显示；'
      '缓存 ${cache.length} 项 ${(cache.bytes / (1 << 20)).toStringAsFixed(1)} MB，'
      '命中 ${cache.hits}，淘汰 ${cache.evictions}，内存下限拒绝 ${cache.refusedByMemory} / 清空 ${cache.clearedByMemory}',
    );
  }

  for (final seed in [1, 2, 3, 4]) {
    test('随机编辑序列（种子 $seed）：带缓存的渲染 ≡ 冷渲染', () async {
      await session(
        seed,
        make: (s, avail) => switch (seed % 4) {
          // 预算很小：一次渲染里不断淘汰
          2 => TileCache(budgetBytes: 600 << 10, availableMemory: () => null),
          // Android 的内存下限：可用内存忽高忽低
          3 => TileCache(
            budgetBytes: 64 << 20,
            stopBelowBytes: TileCache.androidStopBelowBytes,
            clearBelowBytes: TileCache.androidClearBelowBytes,
            availableMemory: avail,
          ),
          _ => TileCache(availableMemory: () => null),
        },
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
