// The off-heap CPU buffer of an export: reading and writing rectangles, range errors, release,
// access by address from another isolate.
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/render/export/export_pixels.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

void main() {
  test('writeRect / readRect: a written rectangle reads back unchanged and nothing else is touched', () {
    final px = ExportPixels.allocate(7, 5);
    addTearDown(px.dispose);
    px.bytes.fillRange(0, px.lengthInBytes, 9);
    const rect = TileRect(2, 1, 6, 4);
    final data = Uint8List.fromList([for (var i = 0; i < rect.area * 4; i++) (i * 7 + 3) & 255]);
    px.writeRect(rect, data);
    expect(px.readRect(rect), data);
    final all = px.bytes;
    for (var y = 0; y < 5; y++) {
      for (var x = 0; x < 7; x++) {
        final inside = x >= 2 && x < 6 && y >= 1 && y < 4;
        if (!inside) expect(all.sublist((y * 7 + x) * 4, (y * 7 + x) * 4 + 4), [9, 9, 9, 9]);
      }
    }
    expect(px.readRect(const TileRect(0, 0, 7, 5)), all);
  });

  test('throws when out of range or when sizes do not match', () {
    final px = ExportPixels.allocate(4, 4);
    addTearDown(px.dispose);
    expect(() => px.writeRect(const TileRect(2, 2, 5, 4), Uint8List(3 * 2 * 4)), throwsArgumentError);
    expect(() => px.writeRect(const TileRect(-1, 0, 1, 1), Uint8List(2 * 4)), throwsArgumentError);
    expect(() => px.writeRect(const TileRect(0, 0, 2, 2), Uint8List(15)), throwsArgumentError);
    expect(() => px.readRect(const TileRect(0, 0, 4, 5)), throwsArgumentError);
    expect(() => ExportPixels.allocate(0, 3), throwsArgumentError);
    expect(() => ExportPixels.copyOf(Uint8List(7), 1, 2), throwsArgumentError);
  });

  test('dispose may be called repeatedly, pixels are unavailable afterwards and the live count returns to its old value', () {
    final before = ExportPixels.debugLiveCount;
    final px = ExportPixels.copyOf(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]), 2, 1);
    expect(ExportPixels.debugLiveCount, before + 1);
    expect(px.bytes, [1, 2, 3, 4, 5, 6, 7, 8]);
    px.dispose();
    px.dispose();
    expect(px.isDisposed, isTrue);
    expect(ExportPixels.debugLiveCount, before);
    expect(() => px.bytes, throwsStateError);
  });

  test('another isolate reads and writes by address without copying and does not own the memory', () async {
    final before = ExportPixels.debugLiveCount;
    final px = ExportPixels.allocate(100, 50);
    addTearDown(px.dispose);
    final bytes = px.bytes;
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = i & 255;
    }
    final address = px.address;
    final sum = await Isolate.run(() {
      final view = ExportPixels.view(address, 100, 50);
      final b = view.bytes;
      var s = 0;
      for (final v in b) {
        s += v;
      }
      b[0] = 77;
      view.dispose(); // a view does not free the memory
      return s;
    });
    var expected = 0;
    for (var i = 0; i < 100 * 50 * 4; i++) {
      expected += i & 255;
    }
    expect(sum, expected);
    expect(px.bytes[0], 77, reason: 'the isolate wrote to the same memory');
    expect(ExportPixels.debugLiveCount, before + 1);
  });
}
