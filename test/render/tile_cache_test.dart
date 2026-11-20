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
    // 16 KB：同一个矩形的版本留得下两个（1/8），正在画的组件的块可以占到 4 KB（1/4）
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

  test('覆盖率：同一个矩形的版本加起来不超过预算的 1/8，最新的一个总是留着', () {
    // 预算 16 KB：1/8 是 2 KB，1 KB 的块留得下两个版本；4 KB：1/8 不到一块，只留最新的
    const frame = 7, a = 1;
    const whole = TileRect(0, 0, 16, 16);
    final s = [for (var i = 0; i < 40; i++) _stroke('s$i')];
    final big = cache(budget: 16 * _kb);
    for (final n in [16, 32, 33, 34, 35]) {
      big.putCoverage(n, frame, a, whole, s.sublist(0, n), _tile(), total: n);
    }
    expect(big.coverageRegions(frame, a).map((e) => e.key).toSet(), {35, 34});
    final small = cache(budget: 4 * _kb);
    for (final n in [16, 32, 33, 34, 35]) {
      small.putCoverage(n, frame, a, whole, s.sublist(0, n), _tile(), total: n);
    }
    expect(small.coverageRegions(frame, a).map((e) => e.key), [35]);
  });

  test('同一级里先淘汰离视口最远的 tile；没有位置的条目按最久没用', () {
    final c = cache(budget: 4 * _kb);
    c.setFocus(const ui.Rect.fromLTWH(1000, 1000, 1000, 1000));
    ui.Rect at(double x) => ui.Rect.fromLTWH(x, 1000, 512, 512);
    c.put(CacheKind.finalTile, 1, _tile(), at: at(1200)); // 在视口里
    c.put(CacheKind.finalTile, 2, _tile(), at: at(6000)); // 最远
    c.put(CacheKind.finalTile, 3, _tile(), at: at(2600)); // 近
    c.put(CacheKind.patch, 4, _tile()); // 没有位置
    c.put(CacheKind.finalTile, 5, _tile(), at: at(1500));
    expect(c.contains(CacheKind.finalTile, 2), isFalse, reason: '最远的先走，尽管它不是最旧的');
    c.put(CacheKind.finalTile, 6, _tile(), at: at(1600));
    expect(c.contains(CacheKind.finalTile, 3), isFalse, reason: '然后是视口外较近的');
    c.put(CacheKind.finalTile, 7, _tile(), at: at(1700));
    expect(c.contains(CacheKind.finalTile, 1), isFalse, reason: '都在视口里（或没有位置）时按最久没用');
    expect(c.contains(CacheKind.patch, 4), isTrue);
    // 视口移走之后，原来在视口里的变成远的
    c.setFocus(const ui.Rect.fromLTWH(9000, 1000, 1000, 1000));
    c.put(CacheKind.finalTile, 8, _tile(), at: at(9100));
    expect(c.contains(CacheKind.patch, 4), isTrue);
    expect(c.length, 4);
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
    for (var i = 0; i < 4; i++) {
      expect(c.put(CacheKind.finalTile, i, _tile()), isTrue);
    }
    expect(c.bytes, 4 * _kb);

    // 不再变大：放新的要先腾出同样多（淘汰最久没用的）
    avail = 1900 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 10, _tile()), isTrue);
    expect(c.bytes, 4 * _kb, reason: '没有变大');
    expect(c.contains(CacheKind.finalTile, 0), isFalse);
    // 不为低优先级的新条目淘汰高优先级的旧条目
    expect(c.put(CacheKind.finalTile, 11, _tile(), priority: CachePriority.prefetch), isFalse);
    expect(c.refusedByMemory, 1);
    expect(c.bytes, 4 * _kb);

    // 清空
    avail = 1400 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 12, _tile()), isFalse);
    expect(c.length, 0);
    expect(c.clearedByMemory, 1);

    // 恢复之后照常
    avail = 5000 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 13, _tile()), isTrue);
    // 读不到可用内存：不拦
    avail = null;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 14, _tile()), isTrue);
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
