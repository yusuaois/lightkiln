import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../../../core/document/stroke.dart';
import '../../../core/geometry/raster_frame.dart';
import '../../raster/stroke_rasterizer.dart';
import '../../tiles/tile_id.dart';

/// 画笔组件覆盖率的跨次缓存（整图预览的执行器用，[cacheAcrossRenders]；5c 的过渡措施，阶段 6 由按
/// tile 的 TileKey 缓存取代）。
///
/// 每一项 = 某个组件在某个 frame 上（整幅，或其中一块区域）前 n 笔的覆盖率。光栅化器按顺序把笔画合成进 8 位画布，从前 p 笔的
/// 结果接着画后面的笔，与从头画相同（[StrokeRasterizer.rasterize] 的 `base`）。所以：
/// - 笔画没变（改调色、改别的局部调整）：直接用，不画；
/// - 末尾加了笔画（画一笔、重做）：从上一次的结果补画新增的几笔；
/// - 末尾少了笔画（撤销）：从最长的、仍是当前笔画前缀的那一项补画。长度是 [anchorStep] 倍数的项
///   （锚点）单独保留，撤销一步最多补画 `anchorStep − 1` 笔。
///
/// 按区域存时（按 tile 渲染，阶段 6 子步骤 c），调用方给的是「与这块区域相交的笔画」，仍按文档顺序：
/// 新画的一笔与区域不相交时笔画列表没变，直接用；相交时列表末尾多一笔，补画它。
///
/// 前缀按笔画对象的身份比较（文档是不可变的，编辑和历史共用没变的笔画对象），不会把不同的笔画当成
/// 相同；新读进来的文档笔画对象都是新的，第一次从头画。
///
/// 内存：每个组件最多 [maxRecent] 个最近项 + [maxAnchors] 个锚点；总量超过 [budgetBytes] 时先丢各组件
/// 「最新一项」以外的项（最久没用的先丢），还不够再丢别的组件的最新项，但这一次渲染用到的不丢——
/// 只按最久没用的丢时，同一次渲染里后画的组件会把先画的组件挤掉，每次都要从头画（几个组件、预览
/// 分辨率下每项约 30 MB 时就会这样）
///
/// [cacheAcrossRenders]: DocRenderExecutor.cacheAcrossRenders
final class CoverageCache {
  static const anchorStep = 16;
  static const maxRecent = 2;
  static const maxAnchors = 2;
  static const defaultBudgetBytes = 192 << 20;
  final int budgetBytes;

  CoverageCache({this.budgetBytes = defaultBudgetBytes});

  final _byKey = <(String, TileRect?), List<_Entry>>{};
  var _clock = 0;

  /// 当前这一次渲染开始时的时钟：此后用过的项在这次渲染里不丢
  var _renderStart = 0;

  /// 一次渲染开始（执行器在用缓存的渲染开始时调用）
  void beginRender() => _renderStart = _clock;

  /// 上一次 [rasterize] 补画的笔画数（0 = 直接用了缓存的图）
  int lastDrawn = 0;

  /// 缓存的项数（测试用）
  @visibleForTesting
  int get length => _byKey.values.fold(0, (a, l) => a + l.length);

  /// [component]（组件的覆盖率节点 id）的 [strokes] 在 [frame] 上的覆盖率图（调用方持有）。
  /// [region]：按区域存时是哪一块（规范层的像素矩形；[frame] 是这一块的 frame，[strokes] 是与它相交的
  /// 笔画）；整幅时为 null。[draw] 在 `base`（可为空，不由它释放）上接着画给定的笔画，返回新图
  Future<ui.Image> rasterize(
    String component,
    RasterFrame frame,
    List<Stroke> strokes,
    Future<ui.Image> Function(List<Stroke> strokes, ui.Image? base) draw, {
    TileRect? region,
  }) async {
    final key = (component, region);
    final n = strokes.length;
    final hit = _longestPrefix(key, frame, strokes);
    final p = hit?.strokes.length ?? 0;
    lastDrawn = n - p;
    if (hit != null && p == n) return hit.image.clone();

    // 自己持有一份：下面放新项时可能把命中的那一项挤掉
    final hitImage = hit?.image.clone();
    var base = hitImage;
    var from = p;
    ui.Image? owned;
    try {
      // 经过锚点（不含终点）：先画到锚点存一份
      final anchor = (n - 1) ~/ anchorStep * anchorStep;
      if (anchor > p && anchor < n) {
        final img = await draw(strokes.sublist(from, anchor), base);
        _put(key, frame, strokes.sublist(0, anchor), img.clone());
        owned = img;
        base = img;
        from = anchor;
      }
      final out = await draw(strokes.sublist(from), base);
      _put(key, frame, List.of(strokes), out.clone());
      return out;
    } finally {
      hitImage?.dispose();
      owned?.dispose();
    }
  }

  /// 只保留 [components] 这些组件的项（整幅的和各块区域的）
  void retainOnly(Set<String> components) {
    _byKey.removeWhere((k, list) {
      if (components.contains(k.$1)) return false;
      for (final e in list) {
        e.image.dispose();
      }
      return true;
    });
  }

  void clear() => retainOnly(const {});

  _Entry? _longestPrefix((String, TileRect?) key, RasterFrame frame, List<Stroke> strokes) {
    _Entry? best;
    for (final e in _byKey[key] ?? const <_Entry>[]) {
      final len = e.strokes.length;
      if (e.frame != frame || len > strokes.length) continue;
      if (best != null && len <= best.strokes.length) continue;
      if (_isPrefix(e.strokes, strokes)) best = e;
    }
    best?.lastUse = ++_clock;
    return best;
  }

  static bool _isPrefix(List<Stroke> prefix, List<Stroke> of) {
    for (var i = 0; i < prefix.length; i++) {
      if (!identical(prefix[i], of[i])) return false;
    }
    return true;
  }

  void _put((String, TileRect?) key, RasterFrame frame, List<Stroke> strokes, ui.Image image) {
    final list = _byKey.putIfAbsent(key, () => []);
    list.removeWhere((e) {
      final same = e.frame == frame &&
          e.strokes.length == strokes.length &&
          _isPrefix(e.strokes, strokes);
      if (same) e.image.dispose();
      return same;
    });
    list.add(_Entry(frame, strokes, image, ++_clock));
    _trim(list, anchors: false, max: maxRecent);
    _trim(list, anchors: true, max: maxAnchors);
    _trimBudget();
  }

  void _trim(List<_Entry> list, {required bool anchors, required int max}) {
    final group = [
      for (final e in list)
        if (e.isAnchor == anchors) e,
    ]..sort((a, b) => a.lastUse.compareTo(b.lastUse));
    for (var i = 0; i < group.length - max; i++) {
      group[i].image.dispose();
      list.remove(group[i]);
    }
  }

  void _trimBudget() {
    var total = 0;
    for (final list in _byKey.values) {
      for (final e in list) {
        total += e.bytes;
      }
    }
    // 1. 各组件最新项以外的；2. 这次渲染没用到的最新项；3. 超过两倍预算时（画笔组件很多）
    //    这次渲染用到的也丢，只留刚放进去的那一项——那时退化成每次从头画，内存不再涨
    for (final pass in [1, 2, 3]) {
      final limit = pass == 3 ? 2 * budgetBytes : budgetBytes;
      while (total > limit) {
        _Entry? oldest;
        List<_Entry>? owner;
        for (final list in _byKey.values) {
          final latest = list.fold<_Entry?>(
            null,
            (a, e) => a == null || e.lastUse > a.lastUse ? e : a,
          );
          for (final e in list) {
            final keep = switch (pass) {
              1 => identical(e, latest),
              2 => identical(e, latest) && e.lastUse > _renderStart,
              _ => e.lastUse == _clock,
            };
            if (keep) continue;
            if (oldest == null || e.lastUse < oldest.lastUse) {
              oldest = e;
              owner = list;
            }
          }
        }
        if (oldest == null) break;
        oldest.image.dispose();
        owner!.remove(oldest);
        total -= oldest.bytes;
      }
    }
  }
}

final class _Entry {
  final RasterFrame frame;
  final List<Stroke> strokes;
  final ui.Image image;
  int lastUse;

  _Entry(this.frame, this.strokes, this.image, this.lastUse);

  bool get isAnchor => strokes.length % CoverageCache.anchorStep == 0;
  int get bytes => image.width * image.height * 4;
}
