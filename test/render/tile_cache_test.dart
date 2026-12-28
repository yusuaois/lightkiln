// The render cache itself (TileCache): ownership, budget, eviction order, memory floor on Android,
// versions of coverage regions, layers stored by region. No rendering is involved; the images are
// small and made up.
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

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

  test('get returns a clone: the image stays usable after eviction or clearing', () async {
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

  test('only an equal key of the same kind hits; kinds are independent', () {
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

  test('over budget, the least recently used entry goes first and recently used ones stay', () {
    final c = cache(budget: 4 * _kb);
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.finalTile, i, _tile());
    }
    c.get(CacheKind.finalTile, 0)!.dispose(); // 0 was used recently
    c.put(CacheKind.finalTile, 4, _tile());
    expect(c.bytes, 4 * _kb);
    expect(c.contains(CacheKind.finalTile, 0), isTrue);
    expect(c.contains(CacheKind.finalTile, 1), isFalse, reason: '1 is the least recently used');
    expect(c.evictions, 1);
  });

  test('eviction order: results of a drag → coverage of components not being painted → prefetched → the rest, whatever their age', () {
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
    expect(d.contains(CacheKind.finalTile, 1), isTrue, reason: 'promoted to normal, although it is the oldest');
    expect(d.contains(CacheKind.finalTile, 2), isFalse);
  });

  test('transient entries have a share of 1/8 of the budget: within it they do not evict each other and other entries give way, except coverage; beyond it the least recently used one rotates out', () {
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
    expect(c.bytes, 32 * _kb, reason: 'full');

    // One step stores 4 entries (warp result, masks …). All of them stay; the oldest normal entries
    // give way, not coverage and not each other.
    for (var i = 0; i < 4; i++) {
      c.put(CacheKind.mask, 10 + i, _tile(), priority: CachePriority.transient);
    }
    expect([for (var i = 0; i < 4; i++) c.contains(CacheKind.mask, 10 + i)], everyElement(isTrue));
    expect(c.contains(CacheKind.coverage, 3) && c.contains(CacheKind.coverage, 4), isTrue, reason: 'coverage is not evicted for them');
    expect([for (var i = 0; i < 4; i++) c.contains(CacheKind.finalTile, 100 + i)], everyElement(isFalse));
    expect(c.contains(CacheKind.finalTile, 104), isTrue);

    // The next step uses two intermediates again and stores its final tile. The share is full, so
    // the least recently used transient entry goes.
    c.get(CacheKind.mask, 10, keep: CachePriority.transient)!.dispose();
    c.get(CacheKind.mask, 11, keep: CachePriority.transient)!.dispose();
    c.put(CacheKind.finalTile, 20, _tile(), priority: CachePriority.transient);
    c.put(CacheKind.finalTile, 21, _tile(), priority: CachePriority.transient);
    expect(c.contains(CacheKind.mask, 10) && c.contains(CacheKind.mask, 11), isTrue, reason: 'entries used in every step stay');
    expect(c.contains(CacheKind.mask, 12) || c.contains(CacheKind.mask, 13), isFalse, reason: 'entries no longer used go first');
    expect(c.contains(CacheKind.finalTile, 104), isTrue, reason: 'beyond the share no other entry is evicted');
    expect(c.prioritiesOf(CacheKind.mask), everyElement(CachePriority.transient), reason: 'a transient get does not promote');
    expect(c.bytes, 32 * _kb);
  });

  test('entries stored by a drag or draft: a final render that fetches one promotes it and its sources to normal, a transient get does not', () {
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

  test('prefetched tiles: those never shown are evicted before those seen, and showing one (get / touch with keep) makes it and its sources normal', () {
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
    expect(c.prioritiesOf(CacheKind.finalTile).where((p) => p == CachePriority.prefetch).length, 1, reason: 'only 12 has not been shown');
    expect(c.prioritiesOf(CacheKind.warped).where((p) => p == CachePriority.prefetch).length, 1, reason: 'sources are promoted too');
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

  test('prefetch stays within its share: beyond it, it evicts nothing that was seen and only uses free space or replaces prefetched entries', () {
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
    expect(c.contains(CacheKind.finalTile, 100), isFalse, reason: 'replaced the oldest prefetched entry');
    for (var k = 2; k < 16; k++) {
      expect(c.contains(CacheKind.finalTile, k), isTrue, reason: 'the seen tile $k must not be pushed out by prefetching');
    }
    // All prefetched entries have been shown and are normal now, so the share is free again.
    c.get(CacheKind.finalTile, 101, keep: CachePriority.normal)!.dispose();
    c.get(CacheKind.finalTile, 102, keep: CachePriority.normal)!.dispose();
    expect(c.put(CacheKind.finalTile, 103, _tile(), priority: CachePriority.prefetch), isTrue);
    c.get(CacheKind.finalTile, 103, keep: CachePriority.normal)!.dispose();
    // A prefetched entry larger than the share is refused when there is no free space. This does
    // not count as a refusal by the memory floor.
    final refused = c.refusedByMemory;
    expect(c.put(CacheKind.sourceLevel, 200, _image(32, 16), priority: CachePriority.prefetch), isTrue, reason: 'exactly the share');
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
    expect(cov.countOf(CacheKind.coverage), 6, reason: 'seen tiles give way, not coverage');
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

  test('a prefetched entry that was fetched is evicted like a normal one, one that nobody fetched still goes first', () {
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
    expect(c.contains(CacheKind.sourceLevel, 2), isFalse, reason: 'prefetched entries nobody fetched go first');
    expect(c.contains(CacheKind.sourceLevel, 1), isTrue, reason: 'a fetched one counts as normal: it does not go while newer warp results are left');
  });

  test('sources: hitting an entry also refreshes the entries it was computed from, recursively', () {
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
    expect(d.hitsOf(CacheKind.finalTile), 0, reason: 'touch is not a hit');
  });

  test('coverage: blocks of the component being painted (whose stroke count just changed) are evicted last, those of other components first', () {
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
    expect(c.contains(CacheKind.coverage, 5), isTrue, reason: 'b is being painted now');
    expect([1, 3, 4].any((k) => c.contains(CacheKind.coverage, k)), isFalse, reason: 'those of a go first');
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
    expect(left, [105, 106, 107, 108], reason: 'the 4 latest blocks (4 KB) stay');
  });

  test('prewarmed intermediates are guests: stored as normal entries without evicting brush coverage, and fetching does not change the priority of other entries', () {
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
    expect(c.priorityOf(CacheKind.sourceLevel, 50), CachePriority.prefetch, reason: 'still never seen');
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
    expect(c.contains(CacheKind.warped, 60), isFalse, reason: 'transient entries go first');
    expect(c.contains(CacheKind.sourceLevel, 50), isFalse, reason: 'then prefetched ones');
    expect(c.contains(CacheKind.finalTile, 10), isFalse, reason: 'then the least recently used normal ones');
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

  test('the brush components of the selected local adjustment are marked as being painted together, and all are pinned', () {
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
    expect(c.priorityOf(CacheKind.coverage, 2), CachePriority.pinned, reason: 'the first component must be pinned too, not only the last one marked');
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
    expect(pinned, [2, 3, 4, 5], reason: 'the 4 latest blocks (4 KB = 1/4 of the budget)');
  });

  test('component the brush tool points at: the newest version of the block that contains the viewport range is not counted against the 1/4 limit; blocks that only intersect it, old versions and blocks elsewhere are', () {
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
    expect(c.contains(CacheKind.coverage, 50), isFalse, reason: 'blocks of components not being painted go first');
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

  test('held coverage is bounded to one block per slot and component: after small pans while zoomed in, with one block per position, old blocks that intersect the current range are not held', () {
    final c = cache(budget: 16 * _kb);
    const frame = 7, a = 1;
    final s = [for (var i = 0; i < 4; i++) _stroke('s$i')];
    c.markPainting([a]);
    // Pan to 12 positions with the brush tool pointing at the component. Each gets its own block,
    // which intersects the next range.
    for (var i = 0; i < 12; i++) {
      final view = TileRect(8 * i, 0, 8 * i + 16, 16);
      c.holdCoverage(#v, frameKey: frame, rect: view, lineages: [a]);
      expect(c.debugHeldCoverage.length, lessThanOrEqualTo(1), reason: 'position $i, before the new block is ready');
      c.putCoverage(i, frame, a, view, s.sublist(0, 2), _tile(), total: 2);
      expect(c.debugHeldCoverage, {i}, reason: 'position $i');
      expect(c.heldCoverageBytes, _kb);
    }
    final pinnedBytes = [
      for (var k = 0; k < 12; k++)
        if (c.priorityOf(CacheKind.coverage, k) == CachePriority.pinned) k,
    ].length * _kb;
    expect(pinnedBytes, lessThanOrEqualTo(16 * _kb ~/ 4 + _kb), reason: 'pinned coverage totals $pinnedBytes bytes (budget ${16 * _kb})');
  });

  test('releasing a hold unpins the blocks of a component that is no longer being painted', () {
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
      reason: 'after the release no rule covers this block, so it counts as coverage of a component not being painted',
    );
    expect(c.priorityOf(CacheKind.coverage, 21), CachePriority.pinned);
  });

  test('coverage: versions of one rectangle stay within 1/4 of the budget, and the newest always stays', () {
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
    expect(TileCache.coverageVersionShare, 4, reason: '48 MB with a budget of 192 MB');
    final small = cache(budget: 4 * _kb);
    for (final n in [16, 32, 33, 34, 35]) {
      small.putCoverage(n, frame, a, whole, s.sublist(0, n), _tile(), total: n);
    }
    expect(small.coverageRegions(frame, a).map((e) => e.key), [35]);
  });

  test('within a class: intermediates outside the viewport go first, farthest first; final tiles and entries without a position go by least recent use', () {
    final c = cache(budget: 4 * _kb);
    c.setFocus(const ui.Rect.fromLTWH(1000, 1000, 1000, 1000));
    ui.Rect at(double x) => ui.Rect.fromLTWH(x, 1000, 512, 512);
    c.put(CacheKind.patch, 1, _tile()); // no position, oldest: the kind nobody uses after zooming in
    c.put(CacheKind.finalTile, 2, _tile(), at: at(6000)); // final tile far outside the viewport
    c.put(CacheKind.warped, 3, _tile(), at: at(2600)); // intermediate just outside the viewport, newer than the two above
    c.put(CacheKind.finalTile, 4, _tile(), at: at(1200)); // inside the viewport
    c.put(CacheKind.finalTile, 5, _tile(), at: at(1500));
    expect(c.contains(CacheKind.warped, 3), isFalse, reason: 'the intermediate outside the viewport goes first although it is not the oldest');
    c.put(CacheKind.finalTile, 6, _tile(), at: at(1600));
    expect(c.contains(CacheKind.patch, 1), isFalse, reason: 'then by least recent use: an old entry without a position goes before a final tile outside the viewport');
    expect(c.contains(CacheKind.finalTile, 2), isTrue);
    c.put(CacheKind.finalTile, 7, _tile(), at: at(1700));
    expect(c.contains(CacheKind.finalTile, 2), isFalse, reason: 'then the final tile outside the viewport, which is older than the one inside');
    // A tile the user went back to was used recently and does not go first because it is far away.
    c.setFocus(const ui.Rect.fromLTWH(9000, 1000, 1000, 1000));
    c.touch(CacheKind.finalTile, 4);
    c.put(CacheKind.finalTile, 8, _tile(), at: at(9100));
    expect(c.contains(CacheKind.finalTile, 4), isTrue);
    expect(c.contains(CacheKind.finalTile, 5), isFalse, reason: '5 is the least recently used');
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
    expect(d.contains(CacheKind.finalTile, 2), isFalse, reason: 'equally old: the farthest goes first');
    expect(d.contains(CacheKind.finalTile, 1), isTrue);
    expect(d.contains(CacheKind.finalTile, 3), isTrue);
  });

  test('outside the viewport, intermediates (warp results, masks) go before final tiles, even when the final tile is farther; entries inside are not affected', () {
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
    ], reason: 'intermediates outside the viewport from far to near, then final tiles outside it from far to near');
    expect(c.contains(CacheKind.warped, 5), isTrue);
    expect(c.contains(CacheKind.finalTile, 6), isTrue);
  });

  test('an entry larger than a quarter of the budget is not stored', () {
    final c = cache(budget: 8 * _kb);
    expect(c.put(CacheKind.finalTile, 1, _image(32, 32)), isFalse); // 4 KB > 2 KB
    expect(c.put(CacheKind.finalTile, 2, _image(16, 32)), isTrue); // 2 KB
    expect(c.length, 1);
  });

  test('memory floor on Android: below 2 GB the cache stops growing, below 1.5 GB it is cleared', () {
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
    expect(c.bytes, 20 * _kb, reason: 'did not grow');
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

  test('an empty cache (right after switching images) may still grow to 1/4 of the budget while available memory is in the no-growth range', () {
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
      expect(c.put(CacheKind.finalTile, i, _tile()), isTrue, reason: 'image ${i + 1} (within the floor)');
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

  test('checkpoints held while the brush tool points at a component (holdEntries): evicted last, also when stored later; normal entries again after switching the set or releasing the hold', () {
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
      expect(c.contains(k.$1, k.$2), isTrue, reason: '$k should be held');
    }
    expect(c.contains(CacheKind.warped, 2), isFalse, reason: 'entries that are not held are evicted as usual');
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

  test('Android budget by device: 384 MB from a nominal 8 GB, 192 MB below or when unknown, 768 MB from 12 GB with a large screen', () {
    const gb = 1 << 30;
    expect(TileCache.mobileBudgetFor(null), 192 << 20);
    expect(TileCache.mobileBudgetFor((5.6 * gb).round()), 192 << 20, reason: 'nominal 6 GB');
    expect(TileCache.mobileBudgetFor((7.3 * gb).round()), 384 << 20, reason: 'nominal 8 GB (MemTotal is less than nominal)');
    expect(TileCache.mobileBudgetFor(11554244 * 1024), 384 << 20, reason: 'nominal 12 GB, screen unknown');
    // MemTotal from /proc/meminfo and the screen size of a phone and a tablet.
    const phone = 11554244 * 1024, tablet = 11791384 * 1024;
    expect(
      TileCache.mobileBudgetFor(phone, screenPixels: 1116 * 2480),
      384 << 20,
      reason: 'phone: 12 GB, 2.8 MP screen, stays at 384 MB',
    );
    expect(
      TileCache.mobileBudgetFor(tablet, screenPixels: 1800 * 2880),
      768 << 20,
      reason: 'tablet: 12 GB, 5.2 MP screen',
    );
    // Both conditions are required.
    expect(TileCache.mobileBudgetFor((7.3 * gb).round(), screenPixels: 1800 * 2880), 384 << 20, reason: 'large screen with 8 GB');
    expect(TileCache.mobileBudgetFor((9.4 * gb).round(), screenPixels: 1800 * 2880), 384 << 20, reason: 'large screen with nominal 10 GB');
    expect(TileCache.mobileBudgetFor((5.6 * gb).round(), screenPixels: 1800 * 2880), 192 << 20, reason: 'large screen with 6 GB');
    expect(TileCache.mobileBudgetFor(tablet), 384 << 20, reason: 'unknown screen counts as small');
    expect(TileCache.mobileBudgetFor(tablet, screenPixels: 3999999), 384 << 20);
    expect(TileCache.mobileBudgetFor(tablet, screenPixels: 4000000), 768 << 20);
    expect(TileCache.mobileBudgetFor((10.9 * gb).round(), screenPixels: 4000000), 768 << 20, reason: '12 GB with a low reading');
    // With 768 MB a whole-image coverage of 114 MB fits: a single entry and all versions together
    // may each take a quarter.
    expect((768 << 20) * TileCache.maxEntryFraction, greaterThan(114 << 20));
    // The limits for versions and for the painted component follow the budget.
    expect((384 << 20) ~/ TileCache.coverageVersionShare, 96 << 20);
    expect((192 << 20) ~/ TileCache.coverageVersionShare, 48 << 20);
  });

  test('default budget and floor: 192 MB on Android, 768 MB elsewhere, and a memory floor only on a real phone or tablet', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(TileCache.defaultBudgetBytes, 192 << 20);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(TileCache.defaultBudgetBytes, 768 << 20);
    debugDefaultTargetPlatformOverride = null;
    // A host test is on a computer and has no floor. Otherwise nothing could be stored on a machine
    // with little memory available.
    final c = TileCache();
    expect(c.stopBelowBytes, isNull);
    expect(c.clearBelowBytes, isNull);
  }, skip: Platform.isAndroid || Platform.isIOS ? 'a device has the default floor on (device suite)' : false);

  test('coverage regions: a new block replaces the smaller blocks of the same component it contains; a rectangle keeps its 2 latest versions + 2 anchors; other components are untouched', () {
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
    expect(c.coverageRegions(frame, a).map((e) => e.key).toSet(), {2, 4}, reason: 'the contained block 1 is gone');
    expect(c.coverageRegions(frame + 1, a).map((e) => e.key), [3]);
    expect(c.coverageRegions(frame, b).map((e) => e.key), [102], reason: 'components are independent: 101 is gone because 102 contains it');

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

  test('source regions: recently used ones stay up to 1/8 of the budget, the others are evicted first, the latest always stays; whole-layer entries and denoised regions are not affected', () {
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

  test('source regions stored by a snapshot sub-graph are bulk and outside the 1/8 share until the current document reads them; a new block that contains blocks of the current document belongs to it', () {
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
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, b, n], reason: '100, 103, 104');
    // The snapshot sub-graph stores the same key again: it still belongs to the current document.
    c.putRegion(CacheKind.sourceLevel, 104, 7, both, _tile(), forSnapshot: true);
    expect(entry(104).forSnapshot, isFalse);
    // A block that contains only blocks of the snapshot sub-graph belongs to the sub-graph.
    c.putRegion(CacheKind.sourceLevel, 105, 7, const TileRect(300, 0, 400, 16), _tile(), forSnapshot: true);
    expect(c.contains(CacheKind.sourceLevel, 103), isFalse);
    expect(entry(105).forSnapshot, isTrue);
    expect(c.prioritiesOf(CacheKind.sourceLevel), [n, n, b], reason: '100, 104, 105');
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

  test('layers stored by region: finds the block that contains the wanted region, drops old blocks that a new one contains, and keeps layers apart', () async {
    final c = cache(budget: 1 << 20);
    const layer = 7;
    c.putRegion(CacheKind.denoised, 1, layer, const TileRect(0, 0, 256, 256), _tile(1));
    c.putRegion(CacheKind.denoised, 2, layer, const TileRect(256, 0, 512, 256), _tile(2));
    expect(c.findRegion(CacheKind.denoised, layer, const TileRect(300, 10, 400, 200))!.rect, const TileRect(256, 0, 512, 256));
    expect(c.findRegion(CacheKind.denoised, layer, const TileRect(200, 10, 300, 200)), isNull, reason: 'spans two blocks: neither contains it');
    expect(c.findRegion(CacheKind.denoised, layer + 1, const TileRect(10, 10, 20, 20)), isNull);
    c.putRegion(CacheKind.denoised, 3, layer, const TileRect(0, 0, 512, 256), _tile(3));
    expect(c.countOf(CacheKind.denoised), 1, reason: 'the large block contains the two small ones, which are dropped');
    final hit = c.findRegion(CacheKind.denoised, layer, const TileRect(200, 10, 300, 200))!;
    expect(await _red(hit.image), 3);
    hit.image.dispose();
  });
}
