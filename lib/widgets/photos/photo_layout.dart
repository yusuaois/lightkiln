import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/rendering.dart';

/// Places photos in rows as wide as the page. The photos keep their ratio, and the rows are about equally high.
///
/// The photos can be in groups. The children of the grid are, for each group, its heading and then its photos.
class PhotoLayout extends SliverGridLayout {
  /// [ratios] are width / height of all photos, [starts] the index of the first photo in each group, empty for no
  /// groups.
  PhotoLayout({
    required this.width,
    required List<double> ratios,
    required this.starts,
    required double rowHeight,
    required double headingHeight,
    this.captionHeight = 0,
  }) : count = ratios.length + starts.length,
       _cells = Float64List(4 * (ratios.length + starts.length)) {
    // The sum of all ratios before each photo.
    final sums = Float64List(ratios.length + 1);
    for (final (i, ratio) in ratios.indexed) {
      sums[i + 1] = sums[i] + ratio.clamp(narrowest, widest);
    }
    var child = 0, y = 0.0;
    void place(double x, double width, double height) {
      _cells.setAll(4 * child, [y, x, height, width]);
      child++;
    }

    var i = 0;
    for (var group = 0; i < ratios.length; group++) {
      final end = group + 1 < starts.length ? starts[group + 1] : ratios.length;
      if (starts.isNotEmpty) {
        place(0, width, headingHeight);
        y += headingHeight;
      }
      for (final next in _rowEnds(sums, i, end, rowHeight)) {
        final full = _heightOf(sums, i, next);
        // The last row does not grow to fill the page.
        final height = next == end && full > 1.5 * rowHeight ? 1.15 * rowHeight : full;
        for (var x = 0.0; i < next; i++) {
          final w = height * (sums[i + 1] - sums[i]);
          place(x, w, height + captionHeight);
          x += w + gap;
        }
        y += height + captionHeight + gap;
      }
    }
    extent = y;
  }

  static const gap = 4.0;

  /// Limits of the ratio of a cell. Longer photos are cropped.
  static const narrowest = 0.45, widest = 4.0;

  final double width;
  final List<int> starts;

  /// Height of a photo below its picture.
  final double captionHeight;

  /// Number of children.
  final int count;

  late final double extent;

  /// Top, left, height and width of each child.
  final Float64List _cells;

  double _heightOf(Float64List sums, int from, int to) => (width - gap * (to - from - 1)) / (sums[to] - sums[from]);

  /// Splits photos into rows. Compares all splits, so that no single photo is left over at the end when there is a
  /// better one.
  List<int> _rowEnds(Float64List sums, int from, int to, double target) {
    final n = to - from;
    final costs = Float64List(n + 1)..fillRange(1, n + 1, double.infinity);
    final starts = Int32List(n + 1);
    for (var end = 1; end <= n; end++) {
      for (var start = end - 1; start >= 0; start--) {
        final height = _heightOf(sums, from + start, from + end) / target;
        if (height < 0.6 && start < end - 1) break;
        // 0 at the target, and the same for half and twice of it.
        final off = math.min(height, 3.0);
        final cost = costs[start] + off + 1 / off - 2;
        if (cost < costs[end]) {
          costs[end] = cost;
          starts[end] = start;
        }
      }
    }
    final ends = <int>[];
    for (var end = n; end > 0; end = starts[end]) {
      ends.add(from + end);
    }
    return ends.reversed.toList();
  }

  /// The group of [child], and the index of its photo, null for a heading.
  ({int group, int? photo}) itemAt(int child) {
    if (starts.isEmpty) return (group: 0, photo: child);
    // A group begins as many children after its first photo as there are headings before it.
    var low = 0, high = starts.length - 1;
    while (low < high) {
      final mid = (low + high + 1) ~/ 2;
      starts[mid] + mid <= child ? low = mid : high = mid - 1;
    }
    return (group: low, photo: starts[low] + low == child ? null : child - low - 1);
  }

  /// The first child in the row at [offset] from the top of the grid.
  int firstAt(double offset) {
    var child = _lastAt(offset);
    while (child > 0 && topOf(child - 1) == topOf(child)) {
      child--;
    }
    return child;
  }

  /// The last child that begins at or above [offset].
  int _lastAt(double offset) {
    var low = 0, high = count - 1;
    while (low < high) {
      final mid = (low + high + 1) ~/ 2;
      topOf(mid) <= offset ? low = mid : high = mid - 1;
    }
    return low;
  }

  /// The child that shows a photo.
  int childOf(int photo) {
    var low = 0, high = starts.length;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      starts[mid] <= photo ? low = mid + 1 : high = mid;
    }
    return photo + low;
  }

  /// The first photo in the row at [offset] from the top of the grid, or below the heading there.
  int photoAt(double offset) {
    final child = firstAt(offset);
    return itemAt(child).photo ?? itemAt(child + 1).photo!;
  }

  double topOf(int child) => _cells[4 * child];

  Size sizeOf(int child) => Size(_cells[4 * child + 3], _cells[4 * child + 2]);

  @override
  double computeMaxScrollOffset(int childCount) => extent;

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) => SliverGridGeometry(
    scrollOffset: _cells[4 * index],
    crossAxisOffset: _cells[4 * index + 1],
    mainAxisExtent: _cells[4 * index + 2],
    crossAxisExtent: _cells[4 * index + 3],
  );

  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) => firstAt(scrollOffset);

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) => _lastAt(scrollOffset);
}

class PhotoLayoutDelegate extends SliverGridDelegate {
  const PhotoLayoutDelegate(this.layout);

  final PhotoLayout layout;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) => layout;

  @override
  bool shouldRelayout(PhotoLayoutDelegate oldDelegate) => layout != oldDelegate.layout;
}
