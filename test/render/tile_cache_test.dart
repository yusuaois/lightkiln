// 渲染缓存本身（TileCache，阶段 6 子步骤 g）：所有权、预算、淘汰的先后、Android 的内存硬下限、
// 覆盖率区域的版本、按区域存的层。不涉及渲染（图是随手建的小图）。
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

/// [w]×[h] 的纯色图（[v] 写进 R 通道，读回来认得出是哪一张）
ui.Image _image(int w, int h, [int v = 0]) {
  final r = ui.PictureRecorder();
  ui.Canvas(r).drawPaint(ui.Paint()..color = ui.Color.fromARGB(255, v, 0, 0));
  final p = r.endRecording();
  try {
    return p.toImageSync(w, h);
  } finally {
    p.dispose();
  }
}

Future<int> _red(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.getUint8(0);
}

/// 16×16 的图：1024 字节
const _kb = 1024;
ui.Image _tile([int v = 0]) => _image(16, 16, v);

Stroke _stroke(String id) => Stroke(
  id: NodeId(id),
  radius: 4,
  points: StrokePoints.fromVecs(const [Vec2(1, 1), Vec2(5, 5)]),
);

void main() {
  TileCache cache({int budget = 8 * _kb, int? stop, int? clear, AvailableMemory? avail}) {
    final c = TileCache(
      budgetBytes: budget,
      stopBelowBytes: stop,
      clearBelowBytes: clear,
      availableMemory: avail ?? () => null,
    );
    addTearDown(c.clear);
    return c;
  }

  test('get 给的是 clone：缓存淘汰、清空之后手里的图还能用', () async {
    final c = cache();
    expect(c.put(CacheKind.finalTile, 1, _tile(7)), isTrue);
    final a = c.get(CacheKind.finalTile, 1)!;
    c.clear();
    expect(c.length, 0);
    expect(await _red(a), 7);
    a.dispose();
    expect(c.get(CacheKind.finalTile, 1), isNull);
    expect(c.hitsOf(CacheKind.finalTile), 1);
    expect(c.missesOf(CacheKind.finalTile), 1);
  });

  test('同一类里键相同才命中；不同的类互不相干', () {
    final c = cache();
    c.put(CacheKind.finalTile, 1, _tile());
    expect(c.contains(CacheKind.finalTile, 1), isTrue);
    expect(c.contains(CacheKind.warped, 1), isFalse);
    expect(c.contains(CacheKind.finalTile, 2), isFalse);
    // 同一个键再放一次：留原来的，不重复计数
    c.put(CacheKind.finalTile, 1, _tile());
    expect(c.length, 1);
    expect(c.bytes, _kb);
  });

  test('超过预算：先淘汰最久没用的；刚用过的留着', () {
    final c = cache(budget: 4 * _kb);
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    c.get(CacheKind.finalTile, 0)!.dispose(); // 0 刚用过
    c.put(CacheKind.finalTile, 4, _tile());
    expect(c.bytes, 4 * _kb);
    expect(c.contains(CacheKind.finalTile, 0), isTrue);
    expect(c.contains(CacheKind.finalTile, 1), isFalse, reason: '最久没用的是 1');
    expect(c.evictions, 1);
  });

  test('淘汰的先后：拖动中的结果 → 不在画的组件的覆盖率 → 预加载 → 其余；与新旧无关', () {
    final c = cache(budget: 4 * _kb);
    c.put(CacheKind.finalTile, 1, _tile()); // 最旧，但是 normal
    c.put(CacheKind.finalTile, 2, _tile(), priority: CachePriority.prefetch);
    c.putCoverage(3, 7, 0, const TileRect(0, 0, 16, 16), [_stroke('a')], _tile(), total: 1);
    c.put(CacheKind.finalTile, 4, _tile(), priority: CachePriority.transient); // 最新，但是 transient
    final gone = <List<int>>[];
    for (var i = 10; i < 14; i++) {
      c.put(CacheKind.warped, i, _tile());
      gone.add([
        if (!c.contains(CacheKind.finalTile, 4)) 4,
        if (!c.contains(CacheKind.coverage, 3)) 3,
        if (!c.contains(CacheKind.finalTile, 2)) 2,
        if (!c.contains(CacheKind.finalTile, 1)) 1,
      ]);
    }
    expect(gone, [
      [4],
      [4, 3],
      [4, 3, 2],
      [4, 3, 2, 1],
    ]);
    // 再放一次同一个键、优先级更高：升级（拖动中算过、松手后又要的那一个）
    final d = cache(budget: 4 * _kb);
    d.put(CacheKind.finalTile, 1, _tile(), priority: CachePriority.transient);
    d.put(CacheKind.finalTile, 1, _tile());
    d.put(CacheKind.finalTile, 2, _tile(), priority: CachePriority.transient);
    for (var i = 3; i <= 5; i++) {
      d.put(CacheKind.finalTile, i, _tile());
    }
    expect(d.contains(CacheKind.finalTile, 1), isTrue, reason: '升级成 normal 了，虽然最旧');
    expect(d.contains(CacheKind.finalTile, 2), isFalse);
  });

  test('拖动途中的条目有自己的一份（预算的 1/8）：之内不互相淘汰、让出地方的是别的条目（覆盖率除外）；超过后轮换最久没用的', () {
    // 预算 32 KB：拖动途中的那一份是 4 KB（4 个条目）
    final c = cache(budget: 32 * _kb);
    for (var i = 0; i < 28; i++) {
      c.put(CacheKind.finalTile, 100 + i, _tile()); // 普通条目，100 最旧
    }
    c.putCoverage(3, 7, 0, const TileRect(0, 0, 16, 16), [_stroke('a')], _tile(), total: 1);
    c.putCoverage(4, 7, 1, const TileRect(0, 0, 16, 16), [_stroke('b')], _tile(), total: 1);
    expect(c.prioritiesOf(CacheKind.coverage), contains(CachePriority.bulk));
    c.put(CacheKind.sourceLevel, 5, _tile());
    c.put(CacheKind.sourceLevel, 6, _tile());
    expect(c.bytes, 32 * _kb, reason: '满了');

    // 一步里放 4 个（warp 的结果、蒙版……）：都留得下，让出地方的是最旧的普通条目，不是覆盖率、也不是它们自己
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.mask, 10 + i, _tile(), priority: CachePriority.transient);
    }
    expect([for (var i = 0; i < 4; i++) c.contains(CacheKind.mask, 10 + i)], everyElement(isTrue));
    expect(c.contains(CacheKind.coverage, 3) && c.contains(CacheKind.coverage, 4), isTrue, reason: '不为它们淘汰覆盖率');
    expect([for (var i = 0; i < 4; i++) c.contains(CacheKind.finalTile, 100 + i)], everyElement(isFalse));
    expect(c.contains(CacheKind.finalTile, 104), isTrue);

    // 下一步：中间结果又用了一次（刚用过），放这一步的最终 tile——那一份满了，轮换掉的是最久没用的
    c.get(CacheKind.mask, 10, keep: CachePriority.transient)!.dispose();
    c.get(CacheKind.mask, 11, keep: CachePriority.transient)!.dispose();
    c.put(CacheKind.finalTile, 20, _tile(), priority: CachePriority.transient);
    c.put(CacheKind.finalTile, 21, _tile(), priority: CachePriority.transient);
    expect(c.contains(CacheKind.mask, 10) && c.contains(CacheKind.mask, 11), isTrue, reason: '每一步都用的留着');
    expect(c.contains(CacheKind.mask, 12) || c.contains(CacheKind.mask, 13), isFalse, reason: '没再用的先走');
    expect(c.contains(CacheKind.finalTile, 104), isTrue, reason: '超过那一份之后不再淘汰别的条目');
    expect(c.prioritiesOf(CacheKind.mask), everyElement(CachePriority.transient), reason: '拖动途中的取用不提级');
    expect(c.bytes, 32 * _kb);
  });

  test('拖动途中 / 草稿存下的条目：正式的渲染取用时连同来源提成普通条目；拖动途中的取用不提', () {
    final c = cache(budget: 16 * _kb);
    // 一次草稿渲染存下的：整层的修饰结果 → warp 的结果 → 最终结果，都是 transient
    c.put(CacheKind.retouched, 1, _tile(), priority: CachePriority.transient);
    c.put(CacheKind.warped, 2, _tile(), priority: CachePriority.transient);
    c.put(CacheKind.finalTile, 3, _tile(), priority: CachePriority.transient);
    c.link([(CacheKind.warped, 2)], [(CacheKind.retouched, 1)]);
    c.link([(CacheKind.finalTile, 3)], [(CacheKind.warped, 2)]);
    c.put(CacheKind.finalTile, 4, _tile(), priority: CachePriority.transient); // 拖动中别的一步
    List<CachePriority> prio() => [
      ...c.prioritiesOf(CacheKind.retouched),
      ...c.prioritiesOf(CacheKind.warped),
      ...c.prioritiesOf(CacheKind.finalTile),
    ];
    const t = CachePriority.transient, n = CachePriority.normal;
    // 拖动途中的渲染取用（keep 是 transient）、不给 keep：都不提
    c.get(CacheKind.warped, 2, keep: CachePriority.transient)!.dispose();
    c.get(CacheKind.warped, 2)!.dispose();
    expect(prio(), [t, t, t, t]);
    // 正式的渲染命中 warp 的结果：它和它的来源（整层的修饰结果）提成普通条目；没有被用到的不动
    c.get(CacheKind.warped, 2, keep: CachePriority.normal)!.dispose();
    expect(prio(), [n, n, t, t]);
    // touch 也一样（正显示着的 tile）
    c.touch(CacheKind.finalTile, 3, keep: CachePriority.normal);
    expect(prio(), [n, n, n, t]);
    // 不是 transient 的不受影响：不在画的覆盖率还是最先淘汰的那一档
    c.putCoverage(9, 7, 1, const TileRect(0, 0, 16, 16), [_stroke('a')], _tile(), total: 1);
    c.get(CacheKind.coverage, 9, keep: CachePriority.normal)!.dispose();
    expect(c.prioritiesOf(CacheKind.coverage), [CachePriority.bulk]);
  });

  test('预加载的 tile（阶段 6 子步骤 h）：没显示过的先于看过的淘汰；显示（get / touch 带 keep）之后连同来源变成普通条目', () {
    final c = cache(budget: 8 * _kb);
    // 用户看过的 tile：更旧，但是 normal
    c.put(CacheKind.finalTile, 1, _tile());
    c.put(CacheKind.finalTile, 2, _tile());
    // 预加载的三个 tile 和各自的 warp 结果（来源）
    for (final k in [10, 11, 12]) {
      c.put(CacheKind.warped, k, _tile(), priority: CachePriority.prefetch);
      c.put(CacheKind.finalTile, k, _tile(), priority: CachePriority.prefetch);
      c.link([(CacheKind.finalTile, k)], [(CacheKind.warped, k)]);
    }
    expect(c.bytes, 8 * _kb);
    // 另一次预加载取用它们（keep = prefetch）：还是没有人看过
    c.get(CacheKind.finalTile, 10, keep: CachePriority.prefetch)!.dispose();
    c.touch(CacheKind.finalTile, 11, keep: CachePriority.prefetch);
    expect(c.prioritiesOf(CacheKind.finalTile).where((p) => p == CachePriority.prefetch).length, 3);
    // 平移过去，10 显示出来了（缓存里有：get）；11 本来就在画面上的那种情况（touch）
    c.get(CacheKind.finalTile, 10, keep: CachePriority.normal)!.dispose();
    c.touch(CacheKind.finalTile, 11, keep: CachePriority.normal);
    expect(c.prioritiesOf(CacheKind.finalTile).where((p) => p == CachePriority.prefetch).length, 1, reason: '只剩 12 没显示过');
    expect(c.prioritiesOf(CacheKind.warped).where((p) => p == CachePriority.prefetch).length, 1, reason: '来源跟着提级');
    // 再放新的进来：先走的是没显示过的 12（和它的来源），看过的 1、2 和显示过的 10、11 都留着
    c.put(CacheKind.mask, 20, _tile());
    c.put(CacheKind.mask, 21, _tile());
    expect(c.contains(CacheKind.finalTile, 12), isFalse);
    expect(c.contains(CacheKind.warped, 12), isFalse);
    for (final k in [1, 2, 10, 11]) {
      expect(c.contains(CacheKind.finalTile, k), isTrue, reason: 'tile $k');
    }
    expect(c.contains(CacheKind.warped, 10), isTrue);
    expect(c.contains(CacheKind.warped, 11), isTrue);
  });

  test('预加载只占自己那一份（阶段 6 子步骤 h）：超过之后不为它淘汰看过的内容，只用空地方或者换掉别的预加载条目', () {
    final c = cache(budget: 16 * _kb);
    // 份额 = 预算的 1/8 = 2 个 tile。缓存里先放满看过的
    for (var k = 0; k < 16; k++) {
      c.put(CacheKind.finalTile, k, _tile());
    }
    expect(c.bytes, 16 * _kb);
    // 份额之内：照常淘汰最久没用的普通条目
    expect(c.put(CacheKind.finalTile, 100, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(c.put(CacheKind.finalTile, 101, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(c.contains(CacheKind.finalTile, 0), isFalse);
    expect(c.contains(CacheKind.finalTile, 1), isFalse);
    // 份额满了：再放只能换掉别的预加载条目，看过的不动
    expect(c.put(CacheKind.finalTile, 102, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(c.contains(CacheKind.finalTile, 100), isFalse, reason: '换掉了最早的预加载条目');
    for (var k = 2; k < 16; k++) {
      expect(c.contains(CacheKind.finalTile, k), isTrue, reason: '看过的 tile $k 不该被预加载挤走');
    }
    // 预加载的条目都显示过了（变成普通条目），份额空出来
    c.get(CacheKind.finalTile, 101, keep: CachePriority.normal)!.dispose();
    c.get(CacheKind.finalTile, 102, keep: CachePriority.normal)!.dispose();
    expect(c.put(CacheKind.finalTile, 103, _tile(), priority: CachePriority.prefetch), isTrue);
    c.get(CacheKind.finalTile, 103, keep: CachePriority.normal)!.dispose();
    // 比份额大的预加载条目、又没有空地方：不收（不算内存下限的拒绝）
    final refused = c.refusedByMemory;
    expect(c.put(CacheKind.sourceLevel, 200, _image(32, 16), priority: CachePriority.prefetch), isTrue, reason: '正好是份额');
    expect(c.put(CacheKind.sourceLevel, 201, _image(32, 32), priority: CachePriority.prefetch), isFalse);
    expect(c.refusedPrefetch, 1);
    expect(c.refusedByMemory, refused);
    // 预加载从不淘汰画笔覆盖率（它排在最先淘汰的一档，可重画一次很贵）
    final cov = cache(budget: 8 * _kb);
    for (var k = 0; k < 6; k++) {
      cov.putCoverage(300 + k, 1, 7, TileRect(k * 20, 0, k * 20 + 16, 16), const [], _tile(), total: 0);
    }
    cov.put(CacheKind.finalTile, 400, _tile());
    cov.put(CacheKind.finalTile, 401, _tile());
    expect(cov.put(CacheKind.finalTile, 500, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(cov.countOf(CacheKind.coverage), 6, reason: '让出地方的是看过的 tile，不是覆盖率');
    expect(cov.contains(CacheKind.finalTile, 400), isFalse);
    // 只剩覆盖率和别的预加载条目可以让：份额（1 个 tile）满了，换掉那个预加载条目
    expect(cov.put(CacheKind.finalTile, 501, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(cov.countOf(CacheKind.coverage), 6);
    // 普通的条目照常先淘汰覆盖率（bulk）
    expect(cov.put(CacheKind.finalTile, 402, _tile()), isTrue);
    expect(cov.countOf(CacheKind.coverage), lessThan(6));

    // 有空地方的时候不受份额限制
    final roomy = cache(budget: 64 * _kb);
    for (var k = 0; k < 20; k++) {
      expect(roomy.put(CacheKind.finalTile, k, _tile(), priority: CachePriority.prefetch), isTrue);
    }
    expect(roomy.length, 20);
  });

  test('预加载的条目被取用之后按平常的条目淘汰；没人取用的仍然先淘汰', () {
    final c = cache(budget: 4 * _kb);
    c.put(CacheKind.sourceLevel, 1, _tile(), priority: CachePriority.prefetch);
    c.put(CacheKind.sourceLevel, 2, _tile(), priority: CachePriority.prefetch);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [CachePriority.prefetch, CachePriority.prefetch]);
    c.get(CacheKind.sourceLevel, 1)!.dispose();
    expect(c.prioritiesOf(CacheKind.sourceLevel), [CachePriority.normal, CachePriority.prefetch]);
    // contains / touch 不算取用
    expect(c.contains(CacheKind.sourceLevel, 2), isTrue);
    c.touch(CacheKind.sourceLevel, 2);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [CachePriority.normal, CachePriority.prefetch]);
    for (var i = 10; i < 13; i++) {
      c.put(CacheKind.warped, i, _tile());
    }
    expect(c.contains(CacheKind.sourceLevel, 2), isFalse, reason: '没人取用的预加载条目先走');
    expect(c.contains(CacheKind.sourceLevel, 1), isTrue, reason: '取用过的按 normal：比它新的 warp 结果还在时它不先走');
  });

  test('来源：命中一个条目，它是从哪些条目算出来的也算刚用过（递归）', () {
    final c = cache(budget: 6 * _kb);
    c.put(CacheKind.coverage, 1, _tile()); // 蒙版的来源
    c.put(CacheKind.mask, 2, _tile()); // 最终 tile 的来源
    c.put(CacheKind.finalTile, 3, _tile());
    // 来源里可以有它自己、有不在缓存里的键
    c.link([(CacheKind.mask, 2)], [(CacheKind.coverage, 1), (CacheKind.mask, 2)]);
    c.link([(CacheKind.finalTile, 3)], [(CacheKind.mask, 2), (CacheKind.patch, 99)]);
    for (var i = 4; i <= 6; i++) {
      c.put(CacheKind.warped, i, _tile());
    }
    // 命中最终 tile：蒙版、覆盖率也跟着变新。之后放进来的先把 4、5、6 挤走
    c.get(CacheKind.finalTile, 3)!.dispose();
    for (var i = 10; i < 13; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect([for (final k in [4, 5, 6]) c.contains(CacheKind.warped, k)], [false, false, false]);
    expect(c.contains(CacheKind.coverage, 1), isTrue);
    expect(c.contains(CacheKind.mask, 2), isTrue);
    expect(c.contains(CacheKind.finalTile, 3), isTrue);
    // 同时用过的几个里先淘汰后放进来的（结果），来源留到后面
    c.put(CacheKind.finalTile, 13, _tile());
    expect(c.contains(CacheKind.finalTile, 3), isFalse);
    expect(c.contains(CacheKind.mask, 2), isTrue);
    c.put(CacheKind.finalTile, 14, _tile());
    expect(c.contains(CacheKind.mask, 2), isFalse);
    expect(c.contains(CacheKind.coverage, 1), isTrue);

    // touch：手里有这份内容（正显示着），不取图，同样算用过
    final d = cache(budget: 4 * _kb);
    d.put(CacheKind.coverage, 1, _tile());
    d.put(CacheKind.finalTile, 2, _tile());
    d.link([(CacheKind.finalTile, 2)], [(CacheKind.coverage, 1)]);
    d.put(CacheKind.warped, 3, _tile());
    d.put(CacheKind.warped, 4, _tile());
    d.touch(CacheKind.finalTile, 2);
    d.put(CacheKind.warped, 5, _tile());
    d.put(CacheKind.warped, 6, _tile());
    expect([for (final k in [3, 4]) d.contains(CacheKind.warped, k)], [false, false]);
    expect(d.contains(CacheKind.coverage, 1), isTrue);
    expect(d.contains(CacheKind.finalTile, 2), isTrue);
    expect(d.hitsOf(CacheKind.finalTile), 0, reason: 'touch 不算命中');
  });

  test('覆盖率：正在画的组件（笔画数刚变过的）的块最后淘汰，别的组件的最先淘汰', () {
    // 16 KB：同一个矩形的版本、正在画的组件的块都可以占到 4 KB（1/4）
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1, b = 2;
    const whole = TileRect(0, 0, 16, 16), part = TileRect(0, 0, 8, 8);
    final sa = [for (var i = 0; i < 5; i++) _stroke('a$i')];
    final sb = [for (var i = 0; i < 5; i++) _stroke('b$i')];
    // 打开文档：两个组件各有一块，都还不是「正在画的」
    c.putCoverage(1, frame, a, whole, sa.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(2, frame, b, whole, sb.sublist(0, 3), _tile(), total: 3);
    // 给 a 画一笔：它的笔画数变了
    c.putCoverage(3, frame, a, whole, sa.sublist(0, 4), _tile(), total: 4);
    c.putCoverage(4, frame, a, part, sa.sublist(0, 2), _tile(), total: 4);
    for (var i = 10; i < 22; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, 16 * _kb);
    // 缓存满了之后放别的东西：先走的是 b 的覆盖率
    c.put(CacheKind.finalTile, 22, _tile());
    expect(c.contains(CacheKind.coverage, 2), isFalse);
    // 再放很多：tile 一轮一轮地换，a 的三块（比它们都旧、一直没有人取用）还在
    for (var i = 23; i < 60; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect([1, 3, 4].every((k) => c.contains(CacheKind.coverage, k)), isTrue);
    expect(c.contains(CacheKind.finalTile, 10), isFalse);
    // 改去画 b：b 成为正在画的，a 的降到最先淘汰
    c.putCoverage(5, frame, b, whole, sb.sublist(0, 4), _tile(), total: 4);
    for (var i = 60; i < 63; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.coverage, 5), isTrue, reason: 'b 现在是正在画的');
    expect([1, 3, 4].any((k) => c.contains(CacheKind.coverage, k)), isFalse, reason: 'a 的先淘汰');
    // 上限：正在画的组件在各处的块加起来超过预算的 1/4 时，旧的那些按普通条目（会被 tile 换掉）
    final d = cache(budget: 16 * _kb);
    d.putCoverage(100, frame, a, const TileRect(0, 0, 4, 4), sa.sublist(0, 1), _tile(), total: 1);
    for (var i = 0; i < 8; i++) {
      d.putCoverage(101 + i, frame, a, TileRect(100 * i + 100, 0, 100 * i + 116, 16), sa.sublist(0, 2), _tile(), total: 2);
    }
    for (var i = 0; i < 16; i++) {
      d.put(CacheKind.finalTile, i, _tile());
    }
    final left = [for (var i = 0; i < 9; i++) if (d.contains(CacheKind.coverage, 100 + i)) 100 + i];
    expect(left, [105, 106, 107, 108], reason: '最近的 4 块（4 KB）留着');
  });

  test('备料是客人（第 10 项 a）：按普通条目存，但不为它淘汰画笔覆盖率；取用时不改别的条目的优先级', () {
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1, b = 2;
    const whole = TileRect(0, 0, 16, 16);
    final sa = [for (var i = 0; i < 3; i++) _stroke('a$i')];
    final sb = [for (var i = 0; i < 3; i++) _stroke('b$i')];
    // 两个组件的覆盖率（都不是正在画的：最先淘汰的一档）、一个预加载的条目（细一层的源图）、一个拖动途中的
    c.putCoverage(1, frame, a, whole, sa, _tile(), total: 3);
    c.putCoverage(2, frame, b, whole, sb, _tile(), total: 3);
    c.put(CacheKind.sourceLevel, 50, _tile(), priority: CachePriority.prefetch);
    c.put(CacheKind.warped, 60, _tile(), priority: CachePriority.transient);
    expect(c.priorityOf(CacheKind.coverage, 1), CachePriority.bulk);

    // 客人取用：都记成刚用过，优先级不变
    c.get(CacheKind.sourceLevel, 50, guest: true)!.dispose();
    c.get(CacheKind.warped, 60, keep: CachePriority.normal, guest: true)!.dispose();
    expect(c.priorityOf(CacheKind.sourceLevel, 50), CachePriority.prefetch, reason: '还是「没有人看过」');
    expect(c.priorityOf(CacheKind.warped, 60), CachePriority.transient);
    // 客人再放同一个键：预加载的条目不因此提成普通的
    c.put(CacheKind.sourceLevel, 50, _tile(), guest: true);
    expect(c.priorityOf(CacheKind.sourceLevel, 50), CachePriority.prefetch);

    // 填满
    for (var i = 10; i < 22; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, 16 * _kb);
    // 客人放东西：按普通条目存；让出地方的不是覆盖率（虽然它排在最先淘汰的一档）
    for (var i = 100; i < 106; i++) {
      expect(c.put(CacheKind.warped, i, _tile(), guest: true), isTrue);
      expect(c.priorityOf(CacheKind.warped, i), CachePriority.normal);
    }
    expect(c.contains(CacheKind.coverage, 1), isTrue);
    expect(c.contains(CacheKind.coverage, 2), isTrue);
    expect(c.contains(CacheKind.warped, 60), isFalse, reason: '拖动途中的条目先走');
    expect(c.contains(CacheKind.sourceLevel, 50), isFalse, reason: '然后是预加载的');
    expect(c.contains(CacheKind.finalTile, 10), isFalse, reason: '再是最久没用的普通条目');
    // 对照：平常的渲染放东西，先走的是不在画的组件的覆盖率
    expect(c.put(CacheKind.warped, 200, _tile()), isTrue);
    expect(c.contains(CacheKind.coverage, 1), isFalse);

    // 只剩覆盖率可以淘汰时，客人的条目不存
    final d = cache(budget: 4 * _kb);
    for (var i = 0; i < 4; i++) {
      d.putCoverage(i, frame, i, whole, sa, _tile(), total: 3);
    }
    expect(d.put(CacheKind.warped, 1, _tile(), guest: true), isFalse);
    expect(d.refusedPrefetch, 1);
    expect(d.countOf(CacheKind.coverage), 4);

    // 正式的渲染取用预加载的条目：照常提成普通的
    final f = cache();
    f.put(CacheKind.sourceLevel, 1, _tile(), priority: CachePriority.prefetch);
    f.get(CacheKind.sourceLevel, 1, keep: CachePriority.normal)!.dispose();
    expect(f.priorityOf(CacheKind.sourceLevel, 1), CachePriority.normal);
  });

  test('选中的局部调整有几个画笔组件（第 10 项 c）：一起记成正在画的，都钉住', () {
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1, b = 2, x = 3;
    const whole = TileRect(0, 0, 16, 16);
    final s = [for (var i = 0; i < 5; i++) _stroke('s$i')];
    c.putCoverage(1, frame, a, whole, s.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(2, frame, b, whole, s.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(3, frame, x, whole, s.sublist(0, 3), _tile(), total: 3);
    // 选中了带 a、b 两个画笔组件的局部调整
    c.markPainting([a, b]);
    expect(c.priorityOf(CacheKind.coverage, 1), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.coverage, 2), CachePriority.pinned, reason: '原来只有最后记的那一个钉得住');
    expect(c.priorityOf(CacheKind.coverage, 3), CachePriority.bulk);
    // 缓存满了之后一轮一轮地放别的东西：先走的是 x 的，a、b 的都还在
    for (var i = 10; i < 60; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.coverage, 3), isFalse);
    expect(c.contains(CacheKind.coverage, 1), isTrue);
    expect(c.contains(CacheKind.coverage, 2), isTrue);
    // 在 a 上画了一笔（它在这一组里）：这一组不变
    c.putCoverage(4, frame, a, whole, s.sublist(0, 4), _tile(), total: 4);
    expect(c.priorityOf(CacheKind.coverage, 2), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.coverage, 4), CachePriority.pinned);
    // 之后真的在 x 上画（笔画数变了）：x 成为正在画的，a、b 的降下去
    c.putCoverage(5, frame, x, whole, s.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(6, frame, x, whole, s.sublist(0, 4), _tile(), total: 4);
    expect(c.priorityOf(CacheKind.coverage, 6), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.coverage, 2), CachePriority.bulk);
    expect(c.priorityOf(CacheKind.coverage, 4), CachePriority.bulk);
    // 同一组再记一次不折腾；这一组加起来仍然不超过预算的 1/4（最近用过的优先）
    final d = cache(budget: 16 * _kb);
    for (var i = 0; i < 6; i++) {
      d.putCoverage(i, frame, i.isEven ? a : b, TileRect(100 * i, 0, 100 * i + 16, 16), s.sublist(0, 2), _tile(), total: 2);
    }
    d.markPainting([a, b]);
    d.markPainting([b, a]);
    final pinned = [for (var i = 0; i < 6; i++) if (d.priorityOf(CacheKind.coverage, i) == CachePriority.pinned) i];
    expect(pinned, [2, 3, 4, 5], reason: '最近的 4 块（4 KB = 预算的 1/4）');
  });

  test('画笔工具指着的组件（7b 第四段，办法 1）：包住视口范围的那一块的最新一版不算进 1/4 的线；只是相交的、旧版本、范围外照旧', () {
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1, b = 2;
    final s = [for (var i = 0; i < 5; i++) _stroke('s$i')];
    TileRect at(int i) => TileRect(100 * i, 0, 100 * i + 16, 16);
    const view = TileRect(0, 0, 200, 16);
    // 视口要用的范围上备好的那一块（最老）
    c.putCoverage(7, frame, a, view, s.sublist(0, 2), _tile(), total: 2);
    // a 的另外 6 块（各 1 KB，at(0)、at(1) 与范围相交，不包住它）：1/4 的线是 4 KB，只钉得住最近的 4 块
    for (var i = 0; i < 6; i++) {
      c.putCoverage(i, frame, a, at(i), s.sublist(0, 2), _tile(), total: 2);
    }
    c.putCoverage(50, frame, b, at(0), s.sublist(0, 2), _tile(), total: 2);
    c.markPainting([a]);
    List<int> pinned() => [
      for (final k in [0, 1, 2, 3, 4, 5, 7, 8, 9, 50])
        if (c.priorityOf(CacheKind.coverage, k) == CachePriority.pinned) k,
    ];
    expect(pinned(), [2, 3, 4, 5]);
    // 留着的只有包住范围的那一块，不占线（最近的 4 块照样钉住）；与范围相交的 at(0)、at(1) 不因此留着
    c.holdCoverage(#v, frameKey: frame, rect: view, lineages: [a]);
    expect(c.debugHeldCoverage, {7});
    expect(pinned(), [2, 3, 4, 5, 7]);
    // 同一个矩形上的新一版（画了一笔，存回去的）：留的是新的，旧的按原来的规矩
    c.putCoverage(8, frame, a, view, s.sublist(0, 3), _tile(), total: 3);
    expect(c.debugHeldCoverage, {8});
    expect(c.priorityOf(CacheKind.coverage, 7), isNot(CachePriority.pinned));
    // 平移了一小步，新范围的那一块还没备出来：原来留着的那一块（与新范围相交）先留着——刚平移完就落笔、备新的
    // 那一块都要用它
    const moved = TileRect(20, 0, 220, 16);
    c.holdCoverage(#v, frameKey: frame, rect: moved, lineages: [a]);
    expect(c.debugHeldCoverage, {8});
    // 缓存满了：让位的是别的条目，留着的那一块还在；另一个组件（b）的不受影响
    for (var i = 100; i < 140; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.coverage, 8), isTrue);
    expect(c.contains(CacheKind.coverage, 50), isFalse, reason: '不在画的组件的块最先走');
    // 新范围的那一块备出来了：留它，原来那一块不再留
    c.putCoverage(9, frame, a, moved, s.sublist(0, 3), _tile(), total: 3);
    expect(c.debugHeldCoverage, {9});
    // 另一层上的不受影响
    c.putCoverage(60, frame + 1, a, moved, s.sublist(0, 2), _tile(), total: 3);
    expect(c.debugHeldCoverage, {9});
    // 撤掉之后回到 1/4 的线
    c.releaseCoverageHold(#v);
    expect(c.debugHeldCoverage, isEmpty);
    expect(pinned().length, lessThanOrEqualTo(4));
    // 清空时一起撤掉
    c.holdCoverage(#v, frameKey: frame, rect: view, lineages: [a]);
    c.clear();
    c.putCoverage(0, frame, a, view, s.sublist(0, 2), _tile(), total: 2);
    expect(c.debugHeldCoverage, isEmpty);
  });

  test('留着的覆盖率有上限：一个槽、一个组件一块。放大后小步平移、一处一块，与现在的范围相交的旧块不留着', () {
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1;
    final s = [for (var i = 0; i < 4; i++) _stroke('s$i')];
    c.markPainting([a]);
    // 平移 12 处：每到一处备一块（各不相同、都与下一处的范围相交），画笔工具指着它
    for (var i = 0; i < 12; i++) {
      final view = TileRect(8 * i, 0, 8 * i + 16, 16);
      c.holdCoverage(#v, frameKey: frame, rect: view, lineages: [a]);
      expect(c.debugHeldCoverage.length, lessThanOrEqualTo(1), reason: '第 $i 处，新的一块备出来之前');
      c.putCoverage(i, frame, a, view, s.sublist(0, 2), _tile(), total: 2);
      expect(c.debugHeldCoverage, {i}, reason: '第 $i 处');
      expect(c.heldCoverageBytes, _kb);
    }
    final pinnedBytes = [
      for (var k = 0; k < 12; k++)
        if (c.priorityOf(CacheKind.coverage, k) == CachePriority.pinned) k,
    ].length * _kb;
    expect(pinnedBytes, lessThanOrEqualTo(16 * _kb ~/ 4 + _kb), reason: 'pinned 的覆盖率一共 $pinnedBytes 字节（预算 ${16 * _kb}）');
  });

  test('撤掉 hold 时，已经不是「正在画的组件」的块不再是 pinned', () {
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1, b = 2;
    final s = [for (var i = 0; i < 4; i++) _stroke('s$i')];
    const rect = TileRect(0, 0, 16, 16);
    // 选中局部调整 a、画笔工具指着它：备好的那一块留着
    c.putCoverage(10, frame, a, rect, s.sublist(0, 2), _tile(), total: 2);
    c.markPainting([a]);
    c.holdCoverage(#v, frameKey: frame, rect: rect, lineages: [a]);
    expect(c.priorityOf(CacheKind.coverage, 10), CachePriority.pinned);
    // 另一个组件 b 的笔画数变了（撤销 / 重做落在 b 上、别处写回）：b 成为「正在画的」
    c.putCoverage(20, frame, b, const TileRect(100, 0, 116, 16), s.sublist(0, 1), _tile(), total: 1);
    c.putCoverage(21, frame, b, const TileRect(100, 0, 116, 16), s.sublist(0, 2), _tile(), total: 2);
    // a 的那一块还被 hold 留着
    expect(c.debugHeldCoverage, {10});
    expect(c.priorityOf(CacheKind.coverage, 10), CachePriority.pinned);
    // 画笔工具收起来 / 取消选中：撤掉 hold。a 既不是正在画的，也没有被留着
    c.releaseCoverageHold();
    expect(c.debugHeldCoverage, isEmpty);
    expect(
      c.priorityOf(CacheKind.coverage, 10),
      CachePriority.bulk,
      reason: '撤掉 hold 之后这一块不归任何规则管：按不在画的组件的块算',
    );
    expect(c.priorityOf(CacheKind.coverage, 21), CachePriority.pinned);
  });

  test('覆盖率：同一个矩形的版本加起来不超过预算的 1/4，最新的一个总是留着', () {
    // 一块 1 KB。预算 16 KB：1/4 是 4 KB，按个数留（最近 2 个 + 2 个锚点）；8 KB：1/4 是 2 KB，只留得下最近两个；
    // 4 KB：1/4 正好一块，只留最新的
    const frame = 7, a = 1;
    const whole = TileRect(0, 0, 16, 16);
    final s = [for (var i = 0; i < 40; i++) _stroke('s$i')];
    final big = cache(budget: 16 * _kb);
    for (final n in [16, 32, 33, 34, 35]) {
      big.putCoverage(n, frame, a, whole, s.sublist(0, n), _tile(), total: n);
    }
    expect(big.coverageRegions(frame, a).map((e) => e.key).toSet(), {35, 34, 32, 16});
    final mid = cache(budget: 8 * _kb);
    for (final n in [16, 32, 33, 34, 35]) {
      mid.putCoverage(n, frame, a, whole, s.sublist(0, n), _tile(), total: n);
    }
    expect(mid.coverageRegions(frame, a).map((e) => e.key).toSet(), {35, 34});
    expect(TileCache.coverageVersionShare, 4, reason: '192 MB 的预算下是 48 MB（2026-11-20 的决定）');
    final small = cache(budget: 4 * _kb);
    for (final n in [16, 32, 33, 34, 35]) {
      small.putCoverage(n, frame, a, whole, s.sublist(0, n), _tile(), total: n);
    }
    expect(small.coverageRegions(frame, a).map((e) => e.key), [35]);
  });

  test('同一级里：视口外的中间结果从最远的起先走；最终 tile 和没有位置的条目一起按最久没用', () {
    final c = cache(budget: 4 * _kb);
    c.setFocus(const ui.Rect.fromLTWH(1000, 1000, 1000, 1000));
    ui.Rect at(double x) => ui.Rect.fromLTWH(x, 1000, 512, 512);
    c.put(CacheKind.patch, 1, _tile()); // 没有位置，最旧（放大之后没人用的那一类）
    c.put(CacheKind.finalTile, 2, _tile(), at: at(6000)); // 视口外很远的最终 tile
    c.put(CacheKind.warped, 3, _tile(), at: at(2600)); // 视口外不远处的中间结果，比上面两个都新
    c.put(CacheKind.finalTile, 4, _tile(), at: at(1200)); // 在视口里
    c.put(CacheKind.finalTile, 5, _tile(), at: at(1500));
    expect(c.contains(CacheKind.warped, 3), isFalse, reason: '视口外的中间结果先走，尽管它不是最旧的');
    c.put(CacheKind.finalTile, 6, _tile(), at: at(1600));
    expect(c.contains(CacheKind.patch, 1), isFalse, reason: '然后按最久没用：很久没用的、没有位置的条目排在视口外的最终 tile 前面');
    expect(c.contains(CacheKind.finalTile, 2), isTrue);
    c.put(CacheKind.finalTile, 7, _tile(), at: at(1700));
    expect(c.contains(CacheKind.finalTile, 2), isFalse, reason: '再是视口外的最终 tile（它比视口里的旧）');
    // 回去看过的 tile 是刚用过的：不因为离得远就先走
    c.setFocus(const ui.Rect.fromLTWH(9000, 1000, 1000, 1000));
    c.touch(CacheKind.finalTile, 4);
    c.put(CacheKind.finalTile, 8, _tile(), at: at(9100));
    expect(c.contains(CacheKind.finalTile, 4), isTrue);
    expect(c.contains(CacheKind.finalTile, 5), isFalse, reason: '最久没用的是 5');
    // 同样久没用（同一次取用带起来的）：远的先走
    final d = cache(budget: 4 * _kb);
    d.setFocus(const ui.Rect.fromLTWH(1000, 1000, 1000, 1000));
    d.put(CacheKind.finalTile, 1, _tile(), at: at(2600));
    d.put(CacheKind.finalTile, 2, _tile(), at: at(6000));
    d.put(CacheKind.finalTile, 3, _tile(), at: at(1200));
    d.link([(CacheKind.finalTile, 3)], [(CacheKind.finalTile, 1), (CacheKind.finalTile, 2)]);
    d.touch(CacheKind.finalTile, 3); // 三个的「上次使用」变成同一刻
    d.put(CacheKind.patch, 4, _tile());
    d.put(CacheKind.patch, 5, _tile());
    expect(d.contains(CacheKind.finalTile, 2), isFalse, reason: '同样久：最远的先走');
    expect(d.contains(CacheKind.finalTile, 1), isTrue);
    expect(d.contains(CacheKind.finalTile, 3), isTrue);
  });

  test('视口外：中间结果（warp 的结果、蒙版）先于最终 tile 淘汰，哪怕最终 tile 更远；视口里的不受影响', () {
    final c = cache(budget: 6 * _kb);
    c.setFocus(const ui.Rect.fromLTWH(1000, 1000, 1000, 1000));
    ui.Rect at(double x) => ui.Rect.fromLTWH(x, 1000, 512, 512);
    c.put(CacheKind.finalTile, 1, _tile(), at: at(9000)); // 最远的最终 tile，也最旧
    c.put(CacheKind.warped, 2, _tile(), at: at(2600)); // 视口外不远处的中间结果
    c.put(CacheKind.mask, 3, _tile(), at: at(5000)); // 视口外更远的中间结果
    c.put(CacheKind.finalTile, 4, _tile(), at: at(2600)); // 视口外不远处的最终 tile
    c.put(CacheKind.warped, 5, _tile(), at: at(1200)); // 视口里的中间结果
    c.put(CacheKind.finalTile, 6, _tile(), at: at(1200)); // 视口里的最终 tile
    final gone = <List<int>>[];
    for (var i = 10; i < 14; i++) {
      c.put(CacheKind.patch, i, _tile());
      gone.add([
        for (final (kind, key) in const [
          (CacheKind.mask, 3),
          (CacheKind.warped, 2),
          (CacheKind.finalTile, 1),
          (CacheKind.finalTile, 4),
        ])
          if (!c.contains(kind, key)) key,
      ]);
    }
    expect(gone, [
      [3],
      [3, 2],
      [3, 2, 1],
      [3, 2, 1, 4],
    ], reason: '视口外的中间结果从远到近，然后才是视口外的最终 tile 从远到近');
    expect(c.contains(CacheKind.warped, 5), isTrue);
    expect(c.contains(CacheKind.finalTile, 6), isTrue);
  });

  test('太大的条目不存（超过预算的四分之一）', () {
    final c = cache(budget: 8 * _kb);
    expect(c.put(CacheKind.finalTile, 1, _image(32, 32)), isFalse); // 4 KB > 2 KB
    expect(c.put(CacheKind.finalTile, 2, _image(16, 32)), isTrue); // 2 KB
    expect(c.length, 1);
  });

  test('Android 的内存硬下限：低于 2 GB 不再变大，低于 1.5 GB 清空', () {
    int? avail = 6000 << 20;
    final c = cache(
      budget: 64 * _kb,
      stop: TileCache.androidStopBelowBytes,
      clear: TileCache.androidClearBelowBytes,
      avail: () => avail,
    );
    // 放到比底线（预算的 1/4 = 16 KB，见下一个用例）多：20 张
    for (var i = 0; i < 20; i++) {
      expect(c.put(CacheKind.finalTile, i, _tile()), isTrue);
    }
    expect(c.bytes, 20 * _kb);

    // 不再变大：放新的要先腾出同样多（淘汰最久没用的）
    avail = 1900 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 100, _tile()), isTrue);
    expect(c.bytes, 20 * _kb, reason: '没有变大');
    expect(c.contains(CacheKind.finalTile, 0), isFalse);
    // 不为低优先级的新条目淘汰高优先级的旧条目
    expect(c.put(CacheKind.finalTile, 101, _tile(), priority: CachePriority.prefetch), isFalse);
    expect(c.refusedByMemory, 1);
    expect(c.bytes, 20 * _kb);

    // 清空
    avail = 1400 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 112, _tile()), isFalse);
    expect(c.length, 0);
    expect(c.clearedByMemory, 1);

    // 恢复之后照常
    avail = 5000 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 113, _tile()), isTrue);
    // 读不到可用内存：不拦
    avail = null;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 114, _tile()), isTrue);
  });

  test('可用内存在「不再变大」这一档、缓存是空的（刚切图）：仍然可以长到预算的 1/4（第 12 项）', () {
    // 原来这一档里的上限是「现在的大小」：缓存每次切图都清空，空的时候上限是 0，之后每一次 put 都被拒，
    // 直到可用内存回到 2 GB 以上——这张图的渲染缓存等于关着
    int? avail = 1800 << 20;
    final c = cache(
      budget: 64 * _kb,
      stop: TileCache.androidStopBelowBytes,
      clear: TileCache.androidClearBelowBytes,
      avail: () => avail,
    );
    expect(c.length, 0);
    // 底线：预算的 1/4（16 KB = 16 张）
    for (var i = 0; i < 16; i++) {
      expect(c.put(CacheKind.finalTile, i, _tile()), isTrue, reason: '第 ${i + 1} 张（底线之内）');
    }
    expect(c.bytes, 16 * _kb);
    expect(c.refusedByMemory, 0);
    // 到了底线：放一张先腾一张（最久没用的），不再变大
    expect(c.put(CacheKind.finalTile, 100, _tile()), isTrue);
    expect(c.bytes, 16 * _kb);
    expect(c.contains(CacheKind.finalTile, 0), isFalse);
    // 仍然不为低优先级的新条目淘汰高优先级的旧条目
    expect(c.put(CacheKind.finalTile, 101, _tile(), priority: CachePriority.prefetch), isFalse);
    expect(c.bytes, 16 * _kb);

    // 已经比底线大的缓存掉进这一档：照旧不再变大（不缩到底线）
    avail = 6000 << 20;
    c.debugForgetMemoryReading();
    for (var i = 200; i < 216; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, 32 * _kb);
    avail = 1900 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 300, _tile()), isTrue);
    expect(c.bytes, 32 * _kb);

    // 1.5 GB 的硬下限不变：清空，这一次也不存
    avail = 1400 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 301, _tile()), isFalse);
    expect(c.length, 0);
    expect(c.clearedByMemory, 1);
    // 清空之后可用内存回到 1.5–2 GB 之间：又可以长到底线
    avail = 1600 << 20;
    c.debugForgetMemoryReading();
    for (var i = 400; i < 420; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, 16 * _kb);
  });

  test('画笔工具指着时留着的检查点（holdEntries）：最后淘汰，之后放进来的也算；换一组、撤掉之后回到普通条目', () {
    // 16 个 tile 的预算（一个 1 KB）
    final c = TileCache(budgetBytes: 16 * _kb, availableMemory: () => null);
    const slot = #view, other = #mask;
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.warped, i, _tile());
    }
    // 0、1 在缓存里，9 还不在
    c.holdEntries(slot, const [(CacheKind.warped, 0), (CacheKind.warped, 1), (CacheKind.mask, 9)]);
    expect(c.priorityOf(CacheKind.warped, 0), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.warped, 2), CachePriority.normal);
    expect(c.heldEntryBytes, 2 * _kb);
    // 之后才放进来的（拖动途中算的也一样）：放进来就是留着的那一级
    c.put(CacheKind.mask, 9, _tile(), priority: CachePriority.transient);
    expect(c.priorityOf(CacheKind.mask, 9), CachePriority.pinned);
    expect(c.heldEntryBytes, 3 * _kb);
    // 缓存挤：放进两倍预算那么多的条目，留着的一个都不少（它们是最久没用的）
    for (var i = 100; i < 132; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, lessThanOrEqualTo(16 * _kb));
    for (final k in const [(CacheKind.warped, 0), (CacheKind.warped, 1), (CacheKind.mask, 9)]) {
      expect(c.contains(k.$1, k.$2), isTrue, reason: '$k 应当留着');
    }
    expect(c.contains(CacheKind.warped, 2), isFalse, reason: '没有留着的照常淘汰');
    // 另一个槽也留着 1：第一个槽换成别的一组之后，1 还留着，0 回到普通条目
    c.holdEntries(other, const [(CacheKind.warped, 1)]);
    c.holdEntries(slot, const [(CacheKind.mask, 9)]);
    expect(c.priorityOf(CacheKind.warped, 0), CachePriority.normal);
    expect(c.priorityOf(CacheKind.warped, 1), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.mask, 9), CachePriority.pinned);
    // 撤掉：都回到普通条目，照常淘汰（它们最久没用，先走）
    c.releaseEntryHold(slot);
    c.releaseEntryHold(other);
    expect(c.debugHeldEntries, isEmpty);
    expect(c.priorityOf(CacheKind.warped, 1), CachePriority.normal);
    expect(c.priorityOf(CacheKind.mask, 9), CachePriority.normal);
    for (var i = 200; i < 216; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.warped, 0), isFalse);
    expect(c.contains(CacheKind.warped, 1), isFalse);
    expect(c.contains(CacheKind.mask, 9), isFalse);
    // 清空不撤掉登记：之后再放进来的还是留着的那一级
    c.holdEntries(slot, const [(CacheKind.warped, 5)]);
    c.clear();
    c.put(CacheKind.warped, 5, _tile());
    expect(c.priorityOf(CacheKind.warped, 5), CachePriority.pinned);
    c.clear();
  });

  test('Android 的预算按设备分档：标称 8 GB 及以上 384 MB，其余（和读不到时）192 MB；12 GB 及以上又是大屏的 768 MB', () {
    const gb = 1 << 30;
    expect(TileCache.androidBudgetFor(null), 192 << 20);
    expect(TileCache.androidBudgetFor((5.6 * gb).round()), 192 << 20, reason: '标称 6 GB');
    expect(TileCache.androidBudgetFor((7.3 * gb).round()), 384 << 20, reason: '标称 8 GB（MemTotal 比标称的少）');
    expect(TileCache.androidBudgetFor(11554244 * 1024), 384 << 20, reason: '2304FPN6DC：标称 12 GB，不知道屏幕');
    // 两台测试设备（/proc/meminfo 的 MemTotal、wm size）
    const phone = 11554244 * 1024, tablet = 11791384 * 1024;
    expect(
      TileCache.androidBudgetFor(phone, screenPixels: 1116 * 2480),
      384 << 20,
      reason: '手机 2304FPN6DC：12 GB，屏幕 2.8 MP——留在 384 MB',
    );
    expect(
      TileCache.androidBudgetFor(tablet, screenPixels: 1800 * 2880),
      768 << 20,
      reason: '平板 23046RP50C：12 GB，屏幕 5.2 MP',
    );
    // 两个条件都要
    expect(TileCache.androidBudgetFor((7.3 * gb).round(), screenPixels: 1800 * 2880), 384 << 20, reason: '8 GB 的大屏');
    expect(TileCache.androidBudgetFor((9.4 * gb).round(), screenPixels: 1800 * 2880), 384 << 20, reason: '标称 10 GB 的大屏');
    expect(TileCache.androidBudgetFor((5.6 * gb).round(), screenPixels: 1800 * 2880), 192 << 20, reason: '6 GB 的大屏');
    expect(TileCache.androidBudgetFor(tablet), 384 << 20, reason: '屏幕不知道：按小屏');
    expect(TileCache.androidBudgetFor(tablet, screenPixels: 3999999), 384 << 20);
    expect(TileCache.androidBudgetFor(tablet, screenPixels: 4000000), 768 << 20);
    expect(TileCache.androidBudgetFor((10.9 * gb).round(), screenPixels: 4000000), 768 << 20, reason: '12 GB 里读数偏低的');
    // 768 MB 时一份 114 MB 的整幅覆盖率放得进（单个条目的上限、各版本合计的上限都是四分之一）
    expect((768 << 20) * TileCache.maxEntryFraction, greaterThan(114 << 20));
    // 版本上限、正在画的组件的上限跟着预算走
    expect((384 << 20) ~/ TileCache.coverageVersionShare, 96 << 20);
    expect((192 << 20) ~/ TileCache.coverageVersionShare, 48 << 20);
  });

  test('默认的预算和下限：Android 192 MB、别的平台 768 MB；内存下限只在真的 Android 上', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(TileCache.defaultBudgetBytes, 192 << 20);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(TileCache.defaultBudgetBytes, 768 << 20);
    debugDefaultTargetPlatformOverride = null;
    // 主机测试不是 Android：不设下限（否则开发机可用内存少的时候测试里什么都存不进去）
    final c = TileCache();
    expect(c.stopBelowBytes, isNull);
    expect(c.clearBelowBytes, isNull);
  }, skip: Platform.isAndroid ? '真机上默认的下限是开着的（设备套件）' : false);

  test('覆盖率区域：同一个组件被新的一块包住的小块去掉；同一个矩形留最近 2 个版本 + 2 个锚点；别的组件的不动', () {
    final c = cache(budget: 1 << 20);
    const frame = 42, a = 1, b = 2;
    const big = TileRect(0, 0, 100, 100), small = TileRect(10, 10, 50, 50), other = TileRect(200, 0, 300, 100);
    final strokes = [for (var i = 0; i < 40; i++) _stroke('s$i')];
    final strokesB = [for (var i = 0; i < 40; i++) _stroke('t$i')];
    c.putCoverage(1, frame, a, small, strokes.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(2, frame, a, other, strokes.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(3, frame + 1, a, small, strokes.sublist(0, 3), _tile(), total: 3); // 另一层
    c.putCoverage(101, frame, b, small, strokesB.sublist(0, 3), _tile(), total: 3); // 另一个组件
    c.putCoverage(102, frame, b, big, strokesB.sublist(0, 7), _tile(), total: 7);
    c.putCoverage(4, frame, a, big, strokes.sublist(0, 3), _tile(), total: 3);
    expect(c.coverageRegions(frame, a).map((e) => e.key).toSet(), {2, 4}, reason: '被包住的 1 去掉了');
    expect(c.coverageRegions(frame + 1, a).map((e) => e.key), [3]);
    expect(c.coverageRegions(frame, b).map((e) => e.key), [102], reason: '各管各的：101 是被 102 包住去掉的');

    // 同一个矩形的版本：4（3 笔）、5（4 笔）、6（5 笔）→ 只留最近两个
    c.putCoverage(5, frame, a, big, strokes.sublist(0, 4), _tile(), total: 4);
    c.putCoverage(6, frame, a, big, strokes.sublist(0, 5), _tile(), total: 5);
    expect(c.coverageRegions(frame, a).where((e) => e.rect == big).map((e) => e.key).toSet(), {5, 6});
    // 锚点（笔画数是 16 的倍数）另算
    c.putCoverage(7, frame, a, big, strokes.sublist(0, 16), _tile(), total: 16);
    c.putCoverage(8, frame, a, big, strokes.sublist(0, 32), _tile(), total: 32);
    c.putCoverage(9, frame, a, big, strokes.sublist(0, 33), _tile(), total: 33);
    expect(c.coverageRegions(frame, a).where((e) => e.rect == big).map((e) => e.key).toSet(), {6, 9, 7, 8});
    // 这期间另一个组件在同一个矩形上的那一块一直在：版本数的上限按组件算
    expect(c.coverageRegions(frame, b).map((e) => e.key), [102]);
    // 淘汰一块时它的信息一起去掉
    c.clearKind(CacheKind.coverage);
    expect(c.coverageRegions(frame, a), isEmpty);
    expect(c.countOf(CacheKind.coverage), 0);
  });

  test('源图的区域：最近用过的留到预算的 1/8，其余的最先淘汰；最近的一块总是留着；整层的条目、降噪的区域不受影响', () {
    // 一块 1 KB。预算 16 KB：1/8 是 2 KB
    final c = cache(budget: 16 * _kb);
    TileRect at(int i) => TileRect(100 * i, 0, 100 * i + 16, 16);
    for (var i = 0; i < 4; i++) {
      c.putRegion(CacheKind.sourceLevel, 100 + i, 7, at(i), _tile());
    }
    c.put(CacheKind.sourceLevel, 200, _tile()); // 整层的（预热的、整图预览算的）
    c.putRegion(CacheKind.denoised, 300, 9, at(0), _tile());
    // 最近的两块（2 KB）是普通条目，更早的两块降级
    expect(c.prioritiesOf(CacheKind.sourceLevel), [
      CachePriority.bulk,
      CachePriority.bulk,
      CachePriority.normal,
      CachePriority.normal,
      CachePriority.normal, // 整层的
    ]);
    expect(c.prioritiesOf(CacheKind.denoised), [CachePriority.normal]);
    // 回到最早的那一块：它变成最近用的，最久没用的那一块降级
    c.findRegion(CacheKind.sourceLevel, 7, at(0))!.image.dispose();
    expect(c.prioritiesOf(CacheKind.sourceLevel), [
      CachePriority.normal,
      CachePriority.bulk,
      CachePriority.bulk,
      CachePriority.normal,
      CachePriority.normal,
    ]);
    // 缓存满了：降级的先走，哪怕别的条目更旧
    for (var i = 0; i < 12; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.sourceLevel, 101), isFalse);
    expect(c.contains(CacheKind.sourceLevel, 102), isFalse);
    expect(c.contains(CacheKind.sourceLevel, 100), isTrue);
    expect(c.contains(CacheKind.sourceLevel, 103), isTrue);
    // 一块就超过上限：最近的那一块仍然是普通条目
    final small = cache(budget: 4 * _kb);
    small.putRegion(CacheKind.sourceLevel, 1, 7, at(0), _tile());
    small.putRegion(CacheKind.sourceLevel, 2, 7, at(1), _tile());
    expect(small.prioritiesOf(CacheKind.sourceLevel), [CachePriority.bulk, CachePriority.normal]);
  });

  test('源图的区域：快照子图放的一律 bulk、不占 1/8，当前文档取用之后才算；包住当前文档旧块的新块算当前文档的', () {
    // 一块 1 KB。预算 16 KB：1/8 是 2 KB
    final c = cache(budget: 16 * _kb);
    TileRect at(int i) => TileRect(100 * i, 0, 100 * i + 16, 16);
    ({CachePriority priority, bool forSnapshot, TileRect? region, int bytes}) entry(int key) {
      final e = c.debugEntries.firstWhere((e) => e.kind == CacheKind.sourceLevel && e.key == key);
      return (priority: e.priority, forSnapshot: e.forSnapshot, region: e.region, bytes: e.bytes);
    }

    const n = CachePriority.normal, b = CachePriority.bulk;
    c.putRegion(CacheKind.sourceLevel, 100, 7, at(0), _tile());
    c.putRegion(CacheKind.sourceLevel, 101, 7, at(1), _tile());
    // 快照子图放的两块最新，但不占那一份：当前文档的两块照旧
    c.putRegion(CacheKind.sourceLevel, 102, 7, at(2), _tile(), forSnapshot: true);
    c.putRegion(CacheKind.sourceLevel, 103, 7, at(3), _tile(), forSnapshot: true);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, n, b, b]);
    expect(entry(102).forSnapshot, isTrue);
    expect(entry(102).region, at(2));
    expect(entry(102).bytes, _kb);
    expect(entry(100).forSnapshot, isFalse);
    // 快照子图自己取用：还是它的
    c.findRegion(CacheKind.sourceLevel, 7, at(2), forSnapshot: true)!.image.dispose();
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, n, b, b]);
    // 当前文档取用 102：它成了当前文档最近用的，最久没用的 100 降级
    c.findRegion(CacheKind.sourceLevel, 7, at(2))!.image.dispose();
    expect(c.prioritiesOf(CacheKind.sourceLevel), [b, n, n, b]);
    expect(entry(102).forSnapshot, isFalse);
    expect(entry(103).forSnapshot, isTrue);
    // 快照子图放的一块包住了当前文档的 101、102：算当前文档的
    const both = TileRect(100, 0, 216, 16);
    c.putRegion(CacheKind.sourceLevel, 104, 7, both, _tile(), forSnapshot: true);
    expect(c.contains(CacheKind.sourceLevel, 101), isFalse);
    expect(c.contains(CacheKind.sourceLevel, 102), isFalse);
    expect(entry(104).forSnapshot, isFalse);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, b, n], reason: '100、103、104');
    // 同一个键再由快照子图放：还是当前文档的
    c.putRegion(CacheKind.sourceLevel, 104, 7, both, _tile(), forSnapshot: true);
    expect(entry(104).forSnapshot, isFalse);
    // 包住的只有快照子图的块：新块还是快照子图的
    c.putRegion(CacheKind.sourceLevel, 105, 7, const TileRect(300, 0, 400, 16), _tile(), forSnapshot: true);
    expect(c.contains(CacheKind.sourceLevel, 103), isFalse);
    expect(entry(105).forSnapshot, isTrue);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, n, b], reason: '100、104、105');
    // 别的按区域存的种类不记
    c.putRegion(CacheKind.denoised, 300, 9, at(0), _tile(), forSnapshot: true);
    expect(c.prioritiesOf(CacheKind.denoised), [n]);
    expect(c.debugEntries.firstWhere((e) => e.kind == CacheKind.denoised).forSnapshot, isFalse);
    // 缓存满了：快照子图放的先走
    for (var i = 0; i < 13; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.sourceLevel, 105), isFalse);
    expect(c.contains(CacheKind.sourceLevel, 100), isTrue);
    expect(c.contains(CacheKind.sourceLevel, 104), isTrue);
  });

  test('按区域存的层：包住要的区域的那一块；被包住的旧块去掉；别的层不相干', () async {
    final c = cache(budget: 1 << 20);
    const layer = 7;
    c.putRegion(CacheKind.denoised, 1, layer, const TileRect(0, 0, 256, 256), _tile(1));
    c.putRegion(CacheKind.denoised, 2, layer, const TileRect(256, 0, 512, 256), _tile(2));
    expect(c.findRegion(CacheKind.denoised, layer, const TileRect(300, 10, 400, 200))!.rect, const TileRect(256, 0, 512, 256));
    expect(c.findRegion(CacheKind.denoised, layer, const TileRect(200, 10, 300, 200)), isNull, reason: '跨两块：没有一块包住它');
    expect(c.findRegion(CacheKind.denoised, layer + 1, const TileRect(10, 10, 20, 20)), isNull);
    c.putRegion(CacheKind.denoised, 3, layer, const TileRect(0, 0, 512, 256), _tile(3));
    expect(c.countOf(CacheKind.denoised), 1, reason: '两块小的被大的包住，去掉');
    final hit = c.findRegion(CacheKind.denoised, layer, const TileRect(200, 10, 300, 200))!;
    expect(await _red(hit.image), 3);
    hit.image.dispose();
  });
}
