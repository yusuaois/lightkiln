// The rows of the page that picks photos. They are as wide as the page and about equally high, and the photos keep
// their order and their ratio.
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:lightkiln/widgets/photos/photo_layout.dart';

void main() {
  const width = 385.0, target = 104.0, heading = 48.0, gap = PhotoLayout.gap;

  PhotoLayout layoutOf(List<double> ratios, {List<int> starts = const [], double caption = 0}) => PhotoLayout(
    width: width,
    ratios: ratios,
    starts: starts,
    rowHeight: target,
    headingHeight: heading,
    captionHeight: caption,
  );

  /// The children of each row.
  List<List<int>> rowsOf(PhotoLayout layout) {
    final rows = <List<int>>[];
    for (var child = 0; child < layout.count; child++) {
      if (child == 0 || layout.topOf(child) != layout.topOf(child - 1)) rows.add([]);
      rows.last.add(child);
    }
    return rows;
  }

  final random = math.Random(7);
  final ratios = [
    for (var i = 0; i < 400; i++) [3 / 2, 2 / 3, 4 / 3, 3 / 4, 16 / 9, 9 / 20, 1.0, 5.0][random.nextInt(8)],
  ];
  const starts = [0, 1, 3, 30, 31, 200, 399];

  test('rows fill the width, except for the last one of a group; photos keep their ratio', () {
    for (final caption in [0.0, 18.0]) {
      final layout = layoutOf(ratios, starts: starts, caption: caption);
      var y = 0.0;
      for (final row in rowsOf(layout)) {
        final cells = [for (final child in row) layout.getGeometryForChildIndex(child)];
        expect({for (final cell in cells) (cell.scrollOffset, cell.mainAxisExtent)}, {(y, cells.first.mainAxisExtent)});
        expect(cells.first.crossAxisOffset, 0);
        final right = cells.last.crossAxisOffset + cells.last.crossAxisExtent;
        final (:group, :photo) = layout.itemAt(row.first);
        if (photo == null) {
          expect((row.length, right, cells.single.mainAxisExtent), (1, width, heading));
          expect(layout.itemAt(row.first + 1), (group: group, photo: starts[group]));
          y += heading;
          continue;
        }
        final height = cells.first.mainAxisExtent - caption;
        for (final (i, cell) in cells.indexed) {
          final ratio = ratios[photo + i].clamp(PhotoLayout.narrowest, PhotoLayout.widest);
          expect(cell.crossAxisExtent / height, closeTo(ratio, 1e-6));
          if (i > 0) {
            final left = cells[i - 1].crossAxisOffset + cells[i - 1].crossAxisExtent;
            expect(cell.crossAxisOffset, closeTo(left + gap, 1e-6));
          }
        }
        final next = photo + row.length;
        final last = next == ratios.length || starts.contains(next);
        expect(right, last ? lessThan(width + 1e-6) : closeTo(width, 1e-6));
        // A wide photo alone in its row makes it low.
        if (row.length > 1) expect(height, inInclusiveRange(0.6 * target, 2 * target));
        y += height + caption + gap;
      }
      expect(layout.extent, closeTo(y, 1e-6));
      expect(layout.computeMaxScrollOffset(layout.count), layout.extent);
    }
  });

  test('no photo is left over alone when the photos can be split evenly', () {
    expect([for (final row in rowsOf(layoutOf(List.filled(4, 1.5)))) row.length], [2, 2]);
    // The only photo of a day does not fill the width.
    expect(layoutOf([0.75]).sizeOf(0).height, lessThan(1.2 * target));
  });

  test('finds children and photos', () {
    for (final groups in [starts, const <int>[]]) {
      final layout = layoutOf(ratios, starts: groups);
      var photos = 0;
      for (var child = 0; child < layout.count; child++) {
        final (:group, :photo) = layout.itemAt(child);
        if (photo == null) {
          expect(photos, groups[group]);
        } else {
          expect((photo, layout.childOf(photo)), (photos, child));
          photos++;
        }
      }
      expect(photos, ratios.length);

      final rows = rowsOf(layout);
      for (final (i, row) in rows.indexed) {
        final end = i + 1 < rows.length ? layout.topOf(rows[i + 1].first) : layout.extent;
        for (final offset in [layout.topOf(row.first), end - 0.01]) {
          expect(layout.getMinChildIndexForScrollOffset(offset), row.first);
          expect(layout.getMaxChildIndexForScrollOffset(offset), row.last);
          // At a heading, the first photo below it.
          expect(layout.photoAt(offset), layout.itemAt(row.first).photo ?? layout.itemAt(row.first + 1).photo);
        }
      }
    }
  });
}
