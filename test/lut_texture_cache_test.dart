// A LUT that several renders ask for before it is ready is read once. One that is replaced or
// deleted while it is being read is not handed to later callers and stays out of the cache.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/render/cache/lut_texture_cache.dart';

import 'helpers/test_lut.dart';

/// The strongest red in the texture of a [TestLut]: its first gain.
Future<double> _red(LutTexture lut) async {
  final data = (await lut.texture.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  var most = 0;
  for (var i = 0; i < data.lengthInBytes; i += 4) {
    most = math.max(most, data.getUint8(i));
  }
  return most / 255;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final cache = LutTextureCache.instance;

  test('a LUT asked for again while it is being read is read once', () async {
    final lut = await TestLut.create();
    final loads = await Future.wait([for (var i = 0; i < 3; i++) cache.load(lut.name)]);
    expect(loads.first, isNotNull);
    expect({for (final t in loads) t!.serial}, hasLength(1));
    expect((await cache.load(lut.name))!.serial, loads.first!.serial);
  });

  test('a LUT replaced while it is being read: who asks afterwards gets the new content', () async {
    final lut = await TestLut.create(gains: (0.9, 0.8, 0.7));
    final before = cache.load(lut.name);
    lut.replace((0.4, 0.8, 0.7));
    final after = (await cache.load(lut.name))!;
    expect(await _red(after), closeTo(0.4, 0.01));
    expect((await before)!.serial, isNot(after.serial));
    expect(cache.peek(lut.name), same(after));
  });

  test('a LUT deleted while it is being read stays out of the cache', () async {
    final lut = await TestLut.create();
    final deleted = cache.load(lut.name);
    cache.invalidate(lut.name);
    expect(await deleted, isNotNull);
    expect(cache.peek(lut.name), isNull);

    final cleared = cache.load(lut.name);
    cache.clear();
    expect(await cleared, isNotNull);
    expect(cache.peek(lut.name), isNull);
    expect(await cache.load(lut.name), same(cache.peek(lut.name)));
  });

  test('a LUT that is not in the library is looked for again the next time', () async {
    final lut = await TestLut.create();
    final missing = '${lut.name}_none';
    expect(await Future.wait([cache.load(missing), cache.load(missing)]), [null, null]);
    expect(await cache.load(missing), isNull);
    expect(await cache.load(lut.name), isNotNull);
  });
}
