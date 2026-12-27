// When the database has a lens with exactly this name, only that one counts, whether or not its
// calibration covers the camera. The lenses are made up, so the database is not needed.

import 'package:e4pix/services/lens/lens_match.dart';
import 'package:flutter_test/flutter_test.dart';

LensfunLens _lens(String model, double crop, {String mount = 'Foo R'}) =>
    LensfunLens(makers: const ['Foo'], models: [model], mounts: [mount], crop: crop, aspect: 1.5);

const _full = LensfunCamera(makers: ['Foo'], models: ['Full'], mount: 'Foo R', crop: 1);
const _small = LensfunCamera(makers: ['Foo'], models: ['Small'], mount: 'Foo R', crop: 1.6);

String? _find(List<LensfunLens> lenses, LensfunCamera camera, String name, double focal) => findLensfunLens(
  LensfunData(
    cameras: const [_full, _small],
    lenses: lenses,
    compatibleMounts: const {
      'foo r': ['foo f'],
    },
  ),
  camera,
  [name],
  focal,
)?.models.first;

void main() {
  for (final mount in ['Foo R', 'Foo F']) {
    test('只在比机身小的传感器上标定过：说没有，不认成名字更长的另一支（$mount 卡口）', () {
      final lenses = [
        _lens('Foo EF 70-300mm f/4-5.6 IS USM', 1.6, mount: mount),
        _lens('Foo EF 70-300mm f/4-5.6 IS II USM', 1, mount: mount),
      ];
      String? find(LensfunCamera camera, String name) => _find(lenses, camera, name, 200);
      expect(find(_full, 'EF70-300mm f/4-5.6 IS USM'), isNull);
      expect(find(_small, 'EF70-300mm f/4-5.6 IS USM'), 'Foo EF 70-300mm f/4-5.6 IS USM');
      expect(find(_full, 'EF70-300mm f/4-5.6 IS II USM'), 'Foo EF 70-300mm f/4-5.6 IS II USM');
      expect(find(_small, 'EF70-300mm f/4-5.6 IS II USM'), 'Foo EF 70-300mm f/4-5.6 IS II USM');
    });
  }

  test('名字更长的另一支标定时的传感器和机身更接近：还是就叫这个名字的', () {
    final lenses = [_lens('Foo EF 35mm f/1.4L II USM', 1.6), _lens('Foo EF 35mm f/1.4L USM', 1)];
    expect(_find(lenses, _small, 'EF35mm f/1.4L USM', 35), 'Foo EF 35mm f/1.4L USM');
    expect(_find(lenses, _small, 'EF35mm f/1.4L II USM', 35), 'Foo EF 35mm f/1.4L II USM');
  });

  test('末尾的型号对得上时，不去掉型号再找', () {
    final lenses = [_lens('E 70-180mm F2.8 A065', 1.5), _lens('E 70-180mm F2.8 A056', 1)];
    expect(_find(lenses, _full, 'E 70-180mm F2.8 A065', 70), isNull);
    expect(_find(lenses, _full, 'E 70-180mm F2.8 A056', 70), 'E 70-180mm F2.8 A056');
  });

  test('库里没有就叫这个名字的：照旧认名字更长的', () {
    final lenses = [_lens('Foo EF 70-300mm f/4-5.6 IS II USM', 1)];
    expect(_find(lenses, _full, 'EF70-300mm f/4-5.6 II USM', 200), 'Foo EF 70-300mm f/4-5.6 IS II USM');
  });

  test('只有焦距和光圈的不算名字：对得上好几支时说没有', () {
    final lenses = [_lens('Foo 50mm f/1.8', 1), _lens('Foo AF 50mm f/1.8 G', 1)];
    expect(_find(lenses, _full, '50.0 mm f/1.8', 50), isNull);
    expect(_find(lenses.sublist(1), _full, '50.0 mm f/1.8', 50), 'Foo AF 50mm f/1.8 G');
  });

  test('读不出光圈的名字，和库里只差厂名也认', () {
    final lenses = [_lens('Foo 35mm T1.5 Cine Lens', 1)];
    expect(_find(lenses, _full, '35mm T1.5 Cine Lens', 35), 'Foo 35mm T1.5 Cine Lens');
    expect(_find(lenses, _full, '35mm Cine Lens', 35), isNull);
  });
}
