// The render cache itself (TileCache): ownership, budget, eviction order, memory floor on Android,
// versions of coverage regions, layers stored by region. No rendering is involved; the images are
// small and made up.
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

/// Solid [w]×[h] image with [v] in the R channel, so that a readback tells which image it is.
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

/// A 16×16 image: 1024 bytes.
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
    // Storing the same key again keeps the old entry and does not count twice.
    c.put(CacheKind.finalTile, 1, _tile());
    expect(c.length, 1);
    expect(c.bytes, _kb);
  });

  test('超过预算：先淘汰最久没用的；刚用过的留着', () {
    final c = cache(budget: 4 * _kb);
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    c.get(CacheKind.finalTile, 0)!.dispose(); // 0 was used recently
    c.put(CacheKind.finalTile, 4, _tile());
    expect(c.bytes, 4 * _kb);
    expect(c.contains(CacheKind.finalTile, 0), isTrue);
    expect(c.contains(CacheKind.finalTile, 1), isFalse, reason: '最久没用的是 1');
    expect(c.evictions, 1);
  });

  test('淘汰的先后：拖动中的结果 → 不在画的组件的覆盖率 → 预加载 → 其余；与新旧无关', () {
    final c = cache(budget: 4 * _kb);
    c.put(CacheKind.finalTile, 1, _tile()); // oldest, but normal
    c.put(CacheKind.finalTile, 2, _tile(), priority: CachePriority.prefetch);
    c.putCoverage(3, 7, 0, const TileRect(0, 0, 16, 16), [_stroke('a')], _tile(), total: 1);
    c.put(CacheKind.finalTile, 4, _tile(), priority: CachePriority.transient); // newest, but transient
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
    // Storing the same key again with a higher priority promotes it: computed during a drag and
    // wanted again after release.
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
    // Budget 32 KB: the transient share is 4 KB, or 4 entries.
    final c = cache(budget: 32 * _kb);
    for (var i = 0; i < 28; i++) {
      c.put(CacheKind.finalTile, 100 + i, _tile()); // normal entries, 100 is the oldest
    }
    c.putCoverage(3, 7, 0, const TileRect(0, 0, 16, 16), [_stroke('a')], _tile(), total: 1);
    c.putCoverage(4, 7, 1, const TileRect(0, 0, 16, 16), [_stroke('b')], _tile(), total: 1);
    expect(c.prioritiesOf(CacheKind.coverage), contains(CachePriority.bulk));
    c.put(CacheKind.sourceLevel, 5, _tile());
    c.put(CacheKind.sourceLevel, 6, _tile());
    expect(c.bytes, 32 * _kb, reason: '满了');

    // One step stores 4 entries (warp result, masks …). All of them stay; the oldest normal entries
    // give way, not coverage and not each other.
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.mask, 10 + i, _tile(), priority: CachePriority.transient);
    }
    expect([for (var i = 0; i < 4; i++) c.contains(CacheKind.mask, 10 + i)], everyElement(isTrue));
    expect(c.contains(CacheKind.coverage, 3) && c.contains(CacheKind.coverage, 4), isTrue, reason: '不为它们淘汰覆盖率');
    expect([for (var i = 0; i < 4; i++) c.contains(CacheKind.finalTile, 100 + i)], everyElement(isFalse));
    expect(c.contains(CacheKind.finalTile, 104), isTrue);

    // The next step uses two intermediates again and stores its final tile. The share is full, so
    // the least recently used transient entry goes.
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
    // What one draft render stores, all transient: retouched whole layer → warp result → final
    // result.
    c.put(CacheKind.retouched, 1, _tile(), priority: CachePriority.transient);
    c.put(CacheKind.warped, 2, _tile(), priority: CachePriority.transient);
    c.put(CacheKind.finalTile, 3, _tile(), priority: CachePriority.transient);
    c.link([(CacheKind.warped, 2)], [(CacheKind.retouched, 1)]);
    c.link([(CacheKind.finalTile, 3)], [(CacheKind.warped, 2)]);
    c.put(CacheKind.finalTile, 4, _tile(), priority: CachePriority.transient); // another step of the drag
    List<CachePriority> prio() => [
      ...c.prioritiesOf(CacheKind.retouched),
      ...c.prioritiesOf(CacheKind.warped),
      ...c.prioritiesOf(CacheKind.finalTile),
    ];
    const t = CachePriority.transient, n = CachePriority.normal;
    // A transient get (keep is transient) and a get without keep do not promote.
    c.get(CacheKind.warped, 2, keep: CachePriority.transient)!.dispose();
    c.get(CacheKind.warped, 2)!.dispose();
    expect(prio(), [t, t, t, t]);
    // A final render hits the warp result: it and its source (the retouched whole layer) become
    // normal, unused entries do not change.
    c.get(CacheKind.warped, 2, keep: CachePriority.normal)!.dispose();
    expect(prio(), [n, n, t, t]);
    // touch does the same, for tiles on screen.
    c.touch(CacheKind.finalTile, 3, keep: CachePriority.normal);
    expect(prio(), [n, n, n, t]);
    // Other priorities are not affected: coverage that is not being painted stays in the class
    // evicted first.
    c.putCoverage(9, 7, 1, const TileRect(0, 0, 16, 16), [_stroke('a')], _tile(), total: 1);
    c.get(CacheKind.coverage, 9, keep: CachePriority.normal)!.dispose();
    expect(c.prioritiesOf(CacheKind.coverage), [CachePriority.bulk]);
  });

  test('预加载的 tile（阶段 6 子步骤 h）：没显示过的先于看过的淘汰；显示（get / touch 带 keep）之后连同来源变成普通条目', () {
    final c = cache(budget: 8 * _kb);
    // Tiles the user has seen: older, but normal.
    c.put(CacheKind.finalTile, 1, _tile());
    c.put(CacheKind.finalTile, 2, _tile());
    // Three prefetched tiles and their warp results (sources).
    for (final k in [10, 11, 12]) {
      c.put(CacheKind.warped, k, _tile(), priority: CachePriority.prefetch);
      c.put(CacheKind.finalTile, k, _tile(), priority: CachePriority.prefetch);
      c.link([(CacheKind.finalTile, k)], [(CacheKind.warped, k)]);
    }
    expect(c.bytes, 8 * _kb);
    // Another prefetch uses them (keep = prefetch): still nobody has seen them.
    c.get(CacheKind.finalTile, 10, keep: CachePriority.prefetch)!.dispose();
    c.touch(CacheKind.finalTile, 11, keep: CachePriority.prefetch);
    expect(c.prioritiesOf(CacheKind.finalTile).where((p) => p == CachePriority.prefetch).length, 3);
    // After panning, 10 is shown from the cache (get), and 11 stands for a tile that was already on
    // screen (touch).
    c.get(CacheKind.finalTile, 10, keep: CachePriority.normal)!.dispose();
    c.touch(CacheKind.finalTile, 11, keep: CachePriority.normal);
    expect(c.prioritiesOf(CacheKind.finalTile).where((p) => p == CachePriority.prefetch).length, 1, reason: '只剩 12 没显示过');
    expect(c.prioritiesOf(CacheKind.warped).where((p) => p == CachePriority.prefetch).length, 1, reason: '来源跟着提级');
    // Storing new entries first evicts 12, which was never shown, and its source. The seen 1 and 2
    // and the shown 10 and 11 stay.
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
    // The share is 1/8 of the budget, or 2 tiles. Fill the cache with seen tiles first.
    for (var k = 0; k < 16; k++) {
      c.put(CacheKind.finalTile, k, _tile());
    }
    expect(c.bytes, 16 * _kb);
    // Within the share: evicts the least recently used normal entries as usual.
    expect(c.put(CacheKind.finalTile, 100, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(c.put(CacheKind.finalTile, 101, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(c.contains(CacheKind.finalTile, 0), isFalse);
    expect(c.contains(CacheKind.finalTile, 1), isFalse);
    // The share is full: only other prefetched entries can be replaced, seen ones stay.
    expect(c.put(CacheKind.finalTile, 102, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(c.contains(CacheKind.finalTile, 100), isFalse, reason: '换掉了最早的预加载条目');
    for (var k = 2; k < 16; k++) {
      expect(c.contains(CacheKind.finalTile, k), isTrue, reason: '看过的 tile $k 不该被预加载挤走');
    }
    // All prefetched entries have been shown and are normal now, so the share is free again.
    c.get(CacheKind.finalTile, 101, keep: CachePriority.normal)!.dispose();
    c.get(CacheKind.finalTile, 102, keep: CachePriority.normal)!.dispose();
    expect(c.put(CacheKind.finalTile, 103, _tile(), priority: CachePriority.prefetch), isTrue);
    c.get(CacheKind.finalTile, 103, keep: CachePriority.normal)!.dispose();
    // A prefetched entry larger than the share is refused when there is no free space. This does
    // not count as a refusal by the memory floor.
    final refused = c.refusedByMemory;
    expect(c.put(CacheKind.sourceLevel, 200, _image(32, 16), priority: CachePriority.prefetch), isTrue, reason: '正好是份额');
    expect(c.put(CacheKind.sourceLevel, 201, _image(32, 32), priority: CachePriority.prefetch), isFalse);
    expect(c.refusedPrefetch, 1);
    expect(c.refusedByMemory, refused);
    // Prefetching never evicts brush coverage, although it is in the class evicted first: painting
    // it again is expensive.
    final cov = cache(budget: 8 * _kb);
    for (var k = 0; k < 6; k++) {
      cov.putCoverage(300 + k, 1, 7, TileRect(k * 20, 0, k * 20 + 16, 16), const [], _tile(), total: 0);
    }
    cov.put(CacheKind.finalTile, 400, _tile());
    cov.put(CacheKind.finalTile, 401, _tile());
    expect(cov.put(CacheKind.finalTile, 500, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(cov.countOf(CacheKind.coverage), 6, reason: '让出地方的是看过的 tile，不是覆盖率');
    expect(cov.contains(CacheKind.finalTile, 400), isFalse);
    // Only coverage and prefetched entries are left. The share (1 tile) is full, so the prefetched
    // entry is replaced.
    expect(cov.put(CacheKind.finalTile, 501, _tile(), priority: CachePriority.prefetch), isTrue);
    expect(cov.countOf(CacheKind.coverage), 6);
    // A normal entry evicts coverage (bulk) first, as usual.
    expect(cov.put(CacheKind.finalTile, 402, _tile()), isTrue);
    expect(cov.countOf(CacheKind.coverage), lessThan(6));

    // The share does not apply while there is free space.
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
    // contains and touch do not count as fetching.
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
    c.put(CacheKind.coverage, 1, _tile()); // source of the mask
    c.put(CacheKind.mask, 2, _tile()); // source of the final tile
    c.put(CacheKind.finalTile, 3, _tile());
    // The sources may contain the entry itself and keys that are not in the cache.
    c.link([(CacheKind.mask, 2)], [(CacheKind.coverage, 1), (CacheKind.mask, 2)]);
    c.link([(CacheKind.finalTile, 3)], [(CacheKind.mask, 2), (CacheKind.patch, 99)]);
    for (var i = 4; i <= 6; i++) {
      c.put(CacheKind.warped, i, _tile());
    }
    // Hitting the final tile also refreshes the mask and the coverage, so new entries push out 4, 5
    // and 6 first.
    c.get(CacheKind.finalTile, 3)!.dispose();
    for (var i = 10; i < 13; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect([for (final k in [4, 5, 6]) c.contains(CacheKind.warped, k)], [false, false, false]);
    expect(c.contains(CacheKind.coverage, 1), isTrue);
    expect(c.contains(CacheKind.mask, 2), isTrue);
    expect(c.contains(CacheKind.finalTile, 3), isTrue);
    // Among entries used at the same time the one stored last (the result) goes first and the
    // sources stay longer.
    c.put(CacheKind.finalTile, 13, _tile());
    expect(c.contains(CacheKind.finalTile, 3), isFalse);
    expect(c.contains(CacheKind.mask, 2), isTrue);
    c.put(CacheKind.finalTile, 14, _tile());
    expect(c.contains(CacheKind.mask, 2), isFalse);
    expect(c.contains(CacheKind.coverage, 1), isTrue);

    // touch counts as a use without fetching the image, for content that is already on screen.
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
    // With 16 KB, the versions of one rectangle and the blocks of the painted component may each
    // take 4 KB (1/4).
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1, b = 2;
    const whole = TileRect(0, 0, 16, 16), part = TileRect(0, 0, 8, 8);
    final sa = [for (var i = 0; i < 5; i++) _stroke('a$i')];
    final sb = [for (var i = 0; i < 5; i++) _stroke('b$i')];
    // Opening a document: both components have a block and neither is being painted.
    c.putCoverage(1, frame, a, whole, sa.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(2, frame, b, whole, sb.sublist(0, 3), _tile(), total: 3);
    // Paint a stroke into a: its stroke count changes.
    c.putCoverage(3, frame, a, whole, sa.sublist(0, 4), _tile(), total: 4);
    c.putCoverage(4, frame, a, part, sa.sublist(0, 2), _tile(), total: 4);
    for (var i = 10; i < 22; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, 16 * _kb);
    // When the cache is full, new entries first evict the coverage of b.
    c.put(CacheKind.finalTile, 22, _tile());
    expect(c.contains(CacheKind.coverage, 2), isFalse);
    // Store many more: tiles rotate, while the three blocks of a stay although they are older and
    // nobody fetches them.
    for (var i = 23; i < 60; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect([1, 3, 4].every((k) => c.contains(CacheKind.coverage, k)), isTrue);
    expect(c.contains(CacheKind.finalTile, 10), isFalse);
    // Now paint into b: it becomes the painted component and the blocks of a drop to the class
    // evicted first.
    c.putCoverage(5, frame, b, whole, sb.sublist(0, 4), _tile(), total: 4);
    for (var i = 60; i < 63; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.coverage, 5), isTrue, reason: 'b 现在是正在画的');
    expect([1, 3, 4].any((k) => c.contains(CacheKind.coverage, k)), isFalse, reason: 'a 的先淘汰');
    // Limit: once the blocks of the painted component exceed 1/4 of the budget, the older ones
    // count as normal entries and tiles can replace them.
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
    // Coverage of two components that are not being painted (the class evicted first), a prefetched
    // entry (the finer source level) and a transient one.
    c.putCoverage(1, frame, a, whole, sa, _tile(), total: 3);
    c.putCoverage(2, frame, b, whole, sb, _tile(), total: 3);
    c.put(CacheKind.sourceLevel, 50, _tile(), priority: CachePriority.prefetch);
    c.put(CacheKind.warped, 60, _tile(), priority: CachePriority.transient);
    expect(c.priorityOf(CacheKind.coverage, 1), CachePriority.bulk);

    // A guest get marks entries as recently used and keeps their priority.
    c.get(CacheKind.sourceLevel, 50, guest: true)!.dispose();
    c.get(CacheKind.warped, 60, keep: CachePriority.normal, guest: true)!.dispose();
    expect(c.priorityOf(CacheKind.sourceLevel, 50), CachePriority.prefetch, reason: '还是「没有人看过」');
    expect(c.priorityOf(CacheKind.warped, 60), CachePriority.transient);
    // A guest that stores the same key again does not promote the prefetched entry.
    c.put(CacheKind.sourceLevel, 50, _tile(), guest: true);
    expect(c.priorityOf(CacheKind.sourceLevel, 50), CachePriority.prefetch);

    // Fill it up.
    for (var i = 10; i < 22; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, 16 * _kb);
    // A guest stores normal entries, but coverage does not give way although it is in the class
    // evicted first.
    for (var i = 100; i < 106; i++) {
      expect(c.put(CacheKind.warped, i, _tile(), guest: true), isTrue);
      expect(c.priorityOf(CacheKind.warped, i), CachePriority.normal);
    }
    expect(c.contains(CacheKind.coverage, 1), isTrue);
    expect(c.contains(CacheKind.coverage, 2), isTrue);
    expect(c.contains(CacheKind.warped, 60), isFalse, reason: '拖动途中的条目先走');
    expect(c.contains(CacheKind.sourceLevel, 50), isFalse, reason: '然后是预加载的');
    expect(c.contains(CacheKind.finalTile, 10), isFalse, reason: '再是最久没用的普通条目');
    // For comparison: an ordinary render first evicts the coverage of components not being painted.
    expect(c.put(CacheKind.warped, 200, _tile()), isTrue);
    expect(c.contains(CacheKind.coverage, 1), isFalse);

    // When only coverage is left to evict, the guest's entry is not stored.
    final d = cache(budget: 4 * _kb);
    for (var i = 0; i < 4; i++) {
      d.putCoverage(i, frame, i, whole, sa, _tile(), total: 3);
    }
    expect(d.put(CacheKind.warped, 1, _tile(), guest: true), isFalse);
    expect(d.refusedPrefetch, 1);
    expect(d.countOf(CacheKind.coverage), 4);

    // A final render that fetches a prefetched entry promotes it as usual.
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
    // Select a local adjustment with the brush components a and b.
    c.markPainting([a, b]);
    expect(c.priorityOf(CacheKind.coverage, 1), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.coverage, 2), CachePriority.pinned, reason: '原来只有最后记的那一个钉得住');
    expect(c.priorityOf(CacheKind.coverage, 3), CachePriority.bulk);
    // Keep storing into the full cache: the blocks of x go first, those of a and b stay.
    for (var i = 10; i < 60; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.coverage, 3), isFalse);
    expect(c.contains(CacheKind.coverage, 1), isTrue);
    expect(c.contains(CacheKind.coverage, 2), isTrue);
    // Paint a stroke into a, which belongs to the group: the group does not change.
    c.putCoverage(4, frame, a, whole, s.sublist(0, 4), _tile(), total: 4);
    expect(c.priorityOf(CacheKind.coverage, 2), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.coverage, 4), CachePriority.pinned);
    // Then really paint into x (its stroke count changes): x becomes the painted component, a and b
    // drop.
    c.putCoverage(5, frame, x, whole, s.sublist(0, 3), _tile(), total: 3);
    c.putCoverage(6, frame, x, whole, s.sublist(0, 4), _tile(), total: 4);
    expect(c.priorityOf(CacheKind.coverage, 6), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.coverage, 2), CachePriority.bulk);
    expect(c.priorityOf(CacheKind.coverage, 4), CachePriority.bulk);
    // Marking the same group again changes nothing, and the group as a whole still gets at most 1/4
    // of the budget, the most recently used first.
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
    // The block prepared for the viewport range (the oldest).
    c.putCoverage(7, frame, a, view, s.sublist(0, 2), _tile(), total: 2);
    // Six more blocks of a, 1 KB each; at(0) and at(1) intersect the range without containing it.
    // The limit of 1/4 is 4 KB, so only the 4 latest can be pinned.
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
    // Only the block that contains the range is held, and it does not use up the limit (the 4
    // latest stay pinned). The intersecting at(0) and at(1) are not held.
    c.holdCoverage(#v, frameKey: frame, rect: view, lineages: [a]);
    expect(c.debugHeldCoverage, {7});
    expect(pinned(), [2, 3, 4, 5, 7]);
    // A new version of the same rectangle, stored after a stroke: the new one is held, the old one
    // follows the ordinary rules.
    c.putCoverage(8, frame, a, view, s.sublist(0, 3), _tile(), total: 3);
    expect(c.debugHeldCoverage, {8});
    expect(c.priorityOf(CacheKind.coverage, 7), isNot(CachePriority.pinned));
    // A small pan, before the block of the new range is ready: the held block intersects the new
    // range and stays, because a stroke right after the pan and the preparation of the new block
    // both need it.
    const moved = TileRect(20, 0, 220, 16);
    c.holdCoverage(#v, frameKey: frame, rect: moved, lineages: [a]);
    expect(c.debugHeldCoverage, {8});
    // With the cache full other entries give way and the held block stays. The other component (b)
    // is not affected.
    for (var i = 100; i < 140; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.coverage, 8), isTrue);
    expect(c.contains(CacheKind.coverage, 50), isFalse, reason: '不在画的组件的块最先走');
    // The block of the new range is ready: it is held and the old one is released.
    c.putCoverage(9, frame, a, moved, s.sublist(0, 3), _tile(), total: 3);
    expect(c.debugHeldCoverage, {9});
    // Blocks of another layer do not matter.
    c.putCoverage(60, frame + 1, a, moved, s.sublist(0, 2), _tile(), total: 3);
    expect(c.debugHeldCoverage, {9});
    // Without the hold the 1/4 limit applies again.
    c.releaseCoverageHold(#v);
    expect(c.debugHeldCoverage, isEmpty);
    expect(pinned().length, lessThanOrEqualTo(4));
    // Clearing the cache removes the hold too.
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
    // Pan to 12 positions with the brush tool pointing at the component. Each gets its own block,
    // which intersects the next range.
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
    // Local adjustment a is selected and the brush tool points at it: the prepared block is held.
    c.putCoverage(10, frame, a, rect, s.sublist(0, 2), _tile(), total: 2);
    c.markPainting([a]);
    c.holdCoverage(#v, frameKey: frame, rect: rect, lineages: [a]);
    expect(c.priorityOf(CacheKind.coverage, 10), CachePriority.pinned);
    // The stroke count of component b changes (an undo or redo that lands in b, or a write from
    // elsewhere): b becomes the painted component.
    c.putCoverage(20, frame, b, const TileRect(100, 0, 116, 16), s.sublist(0, 1), _tile(), total: 1);
    c.putCoverage(21, frame, b, const TileRect(100, 0, 116, 16), s.sublist(0, 2), _tile(), total: 2);
    // The hold still keeps the block of a.
    expect(c.debugHeldCoverage, {10});
    expect(c.priorityOf(CacheKind.coverage, 10), CachePriority.pinned);
    // The brush tool is put away or the selection cleared, which releases the hold. a is neither
    // painted nor held now.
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
    // A block is 1 KB. Budget 16 KB: 1/4 is 4 KB, so the count decides (2 latest + 2 anchors).
    // Budget 8 KB: 2 KB hold only the 2 latest. Budget 4 KB: exactly one block fits, the newest.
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
    c.put(CacheKind.patch, 1, _tile()); // no position, oldest: the kind nobody uses after zooming in
    c.put(CacheKind.finalTile, 2, _tile(), at: at(6000)); // final tile far outside the viewport
    c.put(CacheKind.warped, 3, _tile(), at: at(2600)); // intermediate just outside the viewport, newer than the two above
    c.put(CacheKind.finalTile, 4, _tile(), at: at(1200)); // inside the viewport
    c.put(CacheKind.finalTile, 5, _tile(), at: at(1500));
    expect(c.contains(CacheKind.warped, 3), isFalse, reason: '视口外的中间结果先走，尽管它不是最旧的');
    c.put(CacheKind.finalTile, 6, _tile(), at: at(1600));
    expect(c.contains(CacheKind.patch, 1), isFalse, reason: '然后按最久没用：很久没用的、没有位置的条目排在视口外的最终 tile 前面');
    expect(c.contains(CacheKind.finalTile, 2), isTrue);
    c.put(CacheKind.finalTile, 7, _tile(), at: at(1700));
    expect(c.contains(CacheKind.finalTile, 2), isFalse, reason: '再是视口外的最终 tile（它比视口里的旧）');
    // A tile the user went back to was used recently and does not go first because it is far away.
    c.setFocus(const ui.Rect.fromLTWH(9000, 1000, 1000, 1000));
    c.touch(CacheKind.finalTile, 4);
    c.put(CacheKind.finalTile, 8, _tile(), at: at(9100));
    expect(c.contains(CacheKind.finalTile, 4), isTrue);
    expect(c.contains(CacheKind.finalTile, 5), isFalse, reason: '最久没用的是 5');
    // Equally old (refreshed by the same use): the farther one goes first.
    final d = cache(budget: 4 * _kb);
    d.setFocus(const ui.Rect.fromLTWH(1000, 1000, 1000, 1000));
    d.put(CacheKind.finalTile, 1, _tile(), at: at(2600));
    d.put(CacheKind.finalTile, 2, _tile(), at: at(6000));
    d.put(CacheKind.finalTile, 3, _tile(), at: at(1200));
    d.link([(CacheKind.finalTile, 3)], [(CacheKind.finalTile, 1), (CacheKind.finalTile, 2)]);
    d.touch(CacheKind.finalTile, 3); // gives all three the same time of last use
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
    c.put(CacheKind.finalTile, 1, _tile(), at: at(9000)); // farthest final tile, also the oldest
    c.put(CacheKind.warped, 2, _tile(), at: at(2600)); // intermediate just outside the viewport
    c.put(CacheKind.mask, 3, _tile(), at: at(5000)); // intermediate farther outside
    c.put(CacheKind.finalTile, 4, _tile(), at: at(2600)); // final tile just outside the viewport
    c.put(CacheKind.warped, 5, _tile(), at: at(1200)); // intermediate inside the viewport
    c.put(CacheKind.finalTile, 6, _tile(), at: at(1200)); // final tile inside the viewport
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
    // Store 20 images, more than the floor of 1/4 of the budget (16 KB).
    for (var i = 0; i < 20; i++) {
      expect(c.put(CacheKind.finalTile, i, _tile()), isTrue);
    }
    expect(c.bytes, 20 * _kb);

    // No longer growing: a new entry first evicts as much from the least recently used.
    avail = 1900 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 100, _tile()), isTrue);
    expect(c.bytes, 20 * _kb, reason: '没有变大');
    expect(c.contains(CacheKind.finalTile, 0), isFalse);
    // A new entry of low priority does not evict older entries of higher priority.
    expect(c.put(CacheKind.finalTile, 101, _tile(), priority: CachePriority.prefetch), isFalse);
    expect(c.refusedByMemory, 1);
    expect(c.bytes, 20 * _kb);

    // Cleared.
    avail = 1400 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 112, _tile()), isFalse);
    expect(c.length, 0);
    expect(c.clearedByMemory, 1);

    // Back to normal once memory has recovered.
    avail = 5000 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 113, _tile()), isTrue);
    // When the available memory cannot be read, nothing is refused.
    avail = null;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 114, _tile()), isTrue);
  });

  test('可用内存在「不再变大」这一档、缓存是空的（刚切图）：仍然可以长到预算的 1/4（第 12 项）', () {
    // The limit in this range must not be the current size: the cache is cleared at every image
    // switch, so an empty one would refuse every put until memory is back above 2 GB.
    int? avail = 1800 << 20;
    final c = cache(
      budget: 64 * _kb,
      stop: TileCache.androidStopBelowBytes,
      clear: TileCache.androidClearBelowBytes,
      avail: () => avail,
    );
    expect(c.length, 0);
    // Floor: 1/4 of the budget (16 KB = 16 images).
    for (var i = 0; i < 16; i++) {
      expect(c.put(CacheKind.finalTile, i, _tile()), isTrue, reason: '第 ${i + 1} 张（底线之内）');
    }
    expect(c.bytes, 16 * _kb);
    expect(c.refusedByMemory, 0);
    // At the floor each new image evicts the least recently used one, and the cache does not grow.
    expect(c.put(CacheKind.finalTile, 100, _tile()), isTrue);
    expect(c.bytes, 16 * _kb);
    expect(c.contains(CacheKind.finalTile, 0), isFalse);
    // Still no eviction of older entries of higher priority for a new one of low priority.
    expect(c.put(CacheKind.finalTile, 101, _tile(), priority: CachePriority.prefetch), isFalse);
    expect(c.bytes, 16 * _kb);

    // A cache above the floor that enters this range stops growing, but does not shrink to the
    // floor.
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

    // The hard floor of 1.5 GB still applies: clear, and refuse this entry too.
    avail = 1400 << 20;
    c.debugForgetMemoryReading();
    expect(c.put(CacheKind.finalTile, 301, _tile()), isFalse);
    expect(c.length, 0);
    expect(c.clearedByMemory, 1);
    // After clearing, with available memory back between 1.5 and 2 GB, the cache may grow to the
    // floor again.
    avail = 1600 << 20;
    c.debugForgetMemoryReading();
    for (var i = 400; i < 420; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, 16 * _kb);
  });

  test('画笔工具指着时留着的检查点（holdEntries）：最后淘汰，之后放进来的也算；换一组、撤掉之后回到普通条目', () {
    // Budget of 16 tiles, 1 KB each.
    final c = TileCache(budgetBytes: 16 * _kb, availableMemory: () => null);
    const slot = #view, other = #mask;
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.warped, i, _tile());
    }
    // 0 and 1 are in the cache, 9 is not yet.
    c.holdEntries(slot, const [(CacheKind.warped, 0), (CacheKind.warped, 1), (CacheKind.mask, 9)]);
    expect(c.priorityOf(CacheKind.warped, 0), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.warped, 2), CachePriority.normal);
    expect(c.heldEntryBytes, 2 * _kb);
    // An entry stored later, even a transient one, gets the held priority right away.
    c.put(CacheKind.mask, 9, _tile(), priority: CachePriority.transient);
    expect(c.priorityOf(CacheKind.mask, 9), CachePriority.pinned);
    expect(c.heldEntryBytes, 3 * _kb);
    // Under pressure, with twice the budget stored, no held entry goes although they are the least
    // recently used.
    for (var i = 100; i < 132; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.bytes, lessThanOrEqualTo(16 * _kb));
    for (final k in const [(CacheKind.warped, 0), (CacheKind.warped, 1), (CacheKind.mask, 9)]) {
      expect(c.contains(k.$1, k.$2), isTrue, reason: '$k 应当留着');
    }
    expect(c.contains(CacheKind.warped, 2), isFalse, reason: '没有留着的照常淘汰');
    // Another slot also holds 1. When the first slot switches to another set, 1 stays held and 0
    // becomes normal.
    c.holdEntries(other, const [(CacheKind.warped, 1)]);
    c.holdEntries(slot, const [(CacheKind.mask, 9)]);
    expect(c.priorityOf(CacheKind.warped, 0), CachePriority.normal);
    expect(c.priorityOf(CacheKind.warped, 1), CachePriority.pinned);
    expect(c.priorityOf(CacheKind.mask, 9), CachePriority.pinned);
    // After the release all are normal and go first, as the least recently used.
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
    // Clearing the cache keeps the registration: entries stored later still get the held priority.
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
    // MemTotal from /proc/meminfo and the screen size of a phone and a tablet.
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
    // Both conditions are required.
    expect(TileCache.androidBudgetFor((7.3 * gb).round(), screenPixels: 1800 * 2880), 384 << 20, reason: '8 GB 的大屏');
    expect(TileCache.androidBudgetFor((9.4 * gb).round(), screenPixels: 1800 * 2880), 384 << 20, reason: '标称 10 GB 的大屏');
    expect(TileCache.androidBudgetFor((5.6 * gb).round(), screenPixels: 1800 * 2880), 192 << 20, reason: '6 GB 的大屏');
    expect(TileCache.androidBudgetFor(tablet), 384 << 20, reason: '屏幕不知道：按小屏');
    expect(TileCache.androidBudgetFor(tablet, screenPixels: 3999999), 384 << 20);
    expect(TileCache.androidBudgetFor(tablet, screenPixels: 4000000), 768 << 20);
    expect(TileCache.androidBudgetFor((10.9 * gb).round(), screenPixels: 4000000), 768 << 20, reason: '12 GB 里读数偏低的');
    // With 768 MB a whole-image coverage of 114 MB fits: a single entry and all versions together
    // may each take a quarter.
    expect((768 << 20) * TileCache.maxEntryFraction, greaterThan(114 << 20));
    // The limits for versions and for the painted component follow the budget.
    expect((384 << 20) ~/ TileCache.coverageVersionShare, 96 << 20);
    expect((192 << 20) ~/ TileCache.coverageVersionShare, 48 << 20);
  });

  test('默认的预算和下限：Android 192 MB、别的平台 768 MB；内存下限只在真的 Android 上', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(TileCache.defaultBudgetBytes, 192 << 20);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(TileCache.defaultBudgetBytes, 768 << 20);
    debugDefaultTargetPlatformOverride = null;
    // A host test is not Android and has no floor. Otherwise nothing could be stored on a machine
    // with little memory available.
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
    c.putCoverage(3, frame + 1, a, small, strokes.sublist(0, 3), _tile(), total: 3); // another layer
    c.putCoverage(101, frame, b, small, strokesB.sublist(0, 3), _tile(), total: 3); // another component
    c.putCoverage(102, frame, b, big, strokesB.sublist(0, 7), _tile(), total: 7);
    c.putCoverage(4, frame, a, big, strokes.sublist(0, 3), _tile(), total: 3);
    expect(c.coverageRegions(frame, a).map((e) => e.key).toSet(), {2, 4}, reason: '被包住的 1 去掉了');
    expect(c.coverageRegions(frame + 1, a).map((e) => e.key), [3]);
    expect(c.coverageRegions(frame, b).map((e) => e.key), [102], reason: '各管各的：101 是被 102 包住去掉的');

    // Versions of one rectangle: 4 (3 strokes), 5 (4 strokes), 6 (5 strokes). Only the 2 latest
    // stay.
    c.putCoverage(5, frame, a, big, strokes.sublist(0, 4), _tile(), total: 4);
    c.putCoverage(6, frame, a, big, strokes.sublist(0, 5), _tile(), total: 5);
    expect(c.coverageRegions(frame, a).where((e) => e.rect == big).map((e) => e.key).toSet(), {5, 6});
    // Anchors (stroke counts that are multiples of 16) are counted separately.
    c.putCoverage(7, frame, a, big, strokes.sublist(0, 16), _tile(), total: 16);
    c.putCoverage(8, frame, a, big, strokes.sublist(0, 32), _tile(), total: 32);
    c.putCoverage(9, frame, a, big, strokes.sublist(0, 33), _tile(), total: 33);
    expect(c.coverageRegions(frame, a).where((e) => e.rect == big).map((e) => e.key).toSet(), {6, 9, 7, 8});
    // The block of the other component on the same rectangle is still there: the version limit
    // applies per component.
    expect(c.coverageRegions(frame, b).map((e) => e.key), [102]);
    // Evicting a block also removes its record.
    c.clearKind(CacheKind.coverage);
    expect(c.coverageRegions(frame, a), isEmpty);
    expect(c.countOf(CacheKind.coverage), 0);
  });

  test('源图的区域：最近用过的留到预算的 1/8，其余的最先淘汰；最近的一块总是留着；整层的条目、降噪的区域不受影响', () {
    // A block is 1 KB. With a budget of 16 KB, 1/8 is 2 KB.
    final c = cache(budget: 16 * _kb);
    TileRect at(int i) => TileRect(100 * i, 0, 100 * i + 16, 16);
    for (var i = 0; i < 4; i++) {
      c.putRegion(CacheKind.sourceLevel, 100 + i, 7, at(i), _tile());
    }
    c.put(CacheKind.sourceLevel, 200, _tile()); // whole layer (prewarmed, or computed by the whole-image preview)
    c.putRegion(CacheKind.denoised, 300, 9, at(0), _tile());
    // The two latest blocks (2 KB) are normal, the two older ones are demoted.
    expect(c.prioritiesOf(CacheKind.sourceLevel), [
      CachePriority.bulk,
      CachePriority.bulk,
      CachePriority.normal,
      CachePriority.normal,
      CachePriority.normal, // whole layer
    ]);
    expect(c.prioritiesOf(CacheKind.denoised), [CachePriority.normal]);
    // Going back to the first block makes it the latest and demotes the least recently used one.
    c.findRegion(CacheKind.sourceLevel, 7, at(0))!.image.dispose();
    expect(c.prioritiesOf(CacheKind.sourceLevel), [
      CachePriority.normal,
      CachePriority.bulk,
      CachePriority.bulk,
      CachePriority.normal,
      CachePriority.normal,
    ]);
    // When the cache is full the demoted ones go first, even if other entries are older.
    for (var i = 0; i < 12; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    expect(c.contains(CacheKind.sourceLevel, 101), isFalse);
    expect(c.contains(CacheKind.sourceLevel, 102), isFalse);
    expect(c.contains(CacheKind.sourceLevel, 100), isTrue);
    expect(c.contains(CacheKind.sourceLevel, 103), isTrue);
    // A single block exceeds the limit: the latest one is still normal.
    final small = cache(budget: 4 * _kb);
    small.putRegion(CacheKind.sourceLevel, 1, 7, at(0), _tile());
    small.putRegion(CacheKind.sourceLevel, 2, 7, at(1), _tile());
    expect(small.prioritiesOf(CacheKind.sourceLevel), [CachePriority.bulk, CachePriority.normal]);
  });

  test('源图的区域：快照子图放的一律 bulk、不占 1/8，当前文档取用之后才算；包住当前文档旧块的新块算当前文档的', () {
    // A block is 1 KB. With a budget of 16 KB, 1/8 is 2 KB.
    final c = cache(budget: 16 * _kb);
    TileRect at(int i) => TileRect(100 * i, 0, 100 * i + 16, 16);
    ({CachePriority priority, bool forSnapshot, TileRect? region, int bytes}) entry(int key) {
      final e = c.debugEntries.firstWhere((e) => e.kind == CacheKind.sourceLevel && e.key == key);
      return (priority: e.priority, forSnapshot: e.forSnapshot, region: e.region, bytes: e.bytes);
    }

    const n = CachePriority.normal, b = CachePriority.bulk;
    c.putRegion(CacheKind.sourceLevel, 100, 7, at(0), _tile());
    c.putRegion(CacheKind.sourceLevel, 101, 7, at(1), _tile());
    // The two blocks of the snapshot sub-graph are the newest but outside the share: the two of the
    // current document stay as they are.
    c.putRegion(CacheKind.sourceLevel, 102, 7, at(2), _tile(), forSnapshot: true);
    c.putRegion(CacheKind.sourceLevel, 103, 7, at(3), _tile(), forSnapshot: true);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, n, b, b]);
    expect(entry(102).forSnapshot, isTrue);
    expect(entry(102).region, at(2));
    expect(entry(102).bytes, _kb);
    expect(entry(100).forSnapshot, isFalse);
    // The snapshot sub-graph reads it again: still its own.
    c.findRegion(CacheKind.sourceLevel, 7, at(2), forSnapshot: true)!.image.dispose();
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, n, b, b]);
    // The current document reads 102: it becomes the document's latest, and the least recently used
    // 100 is demoted.
    c.findRegion(CacheKind.sourceLevel, 7, at(2))!.image.dispose();
    expect(c.prioritiesOf(CacheKind.sourceLevel), [b, n, n, b]);
    expect(entry(102).forSnapshot, isFalse);
    expect(entry(103).forSnapshot, isTrue);
    // A block from the snapshot sub-graph that contains the document's 101 and 102 belongs to the
    // current document.
    const both = TileRect(100, 0, 216, 16);
    c.putRegion(CacheKind.sourceLevel, 104, 7, both, _tile(), forSnapshot: true);
    expect(c.contains(CacheKind.sourceLevel, 101), isFalse);
    expect(c.contains(CacheKind.sourceLevel, 102), isFalse);
    expect(entry(104).forSnapshot, isFalse);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, b, n], reason: '100、103、104');
    // The snapshot sub-graph stores the same key again: it still belongs to the current document.
    c.putRegion(CacheKind.sourceLevel, 104, 7, both, _tile(), forSnapshot: true);
    expect(entry(104).forSnapshot, isFalse);
    // A block that contains only blocks of the snapshot sub-graph belongs to the sub-graph.
    c.putRegion(CacheKind.sourceLevel, 105, 7, const TileRect(300, 0, 400, 16), _tile(), forSnapshot: true);
    expect(c.contains(CacheKind.sourceLevel, 103), isFalse);
    expect(entry(105).forSnapshot, isTrue);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, n, b], reason: '100、104、105');
    // Other kinds stored by region are not marked.
    c.putRegion(CacheKind.denoised, 300, 9, at(0), _tile(), forSnapshot: true);
    expect(c.prioritiesOf(CacheKind.denoised), [n]);
    expect(c.debugEntries.firstWhere((e) => e.kind == CacheKind.denoised).forSnapshot, isFalse);
    // When the cache is full, blocks of the snapshot sub-graph go first.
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
