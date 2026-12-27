// Which entry of the lens database the camera and lens names in a photo refer to.
//
// The expected results were computed separately with Lensfun's algorithm for commit 698a39ee of the
// submodule assets/lensfun. After an update, check the table again for new and renamed lenses.

import 'package:lightkiln/services/lens/lens_match.dart';
import 'package:lightkiln/services/lens/lensfun_xml.dart';
import 'package:flutter_test/flutter_test.dart';

const _noLens = 'no such lens', _noCamera = 'no such camera';

/// Maker, camera, lens name and focal length → name in the database and crop factor. Written as
/// LibRaw and the EXIF data of each maker do.
const _names = [
  ('Canon', 'EOS R5', 'RF24-105mm F4 L IS USM', 50, 'Canon RF 24-105mm F4L IS USM', 1),
  ('Canon', 'EOS R6', 'RF24-70mm F2.8 L IS USM', 50, 'Canon RF 24-70mm F2.8L IS USM', 1),
  ('Canon', 'EOS R6', 'RF50mm F1.8 STM', 50, 'Canon RF 50mm F1.8 STM', 1),
  ('Canon', 'EOS 5D Mark IV', 'EF24-70mm f/2.8L II USM', 35, 'Canon EF 24-70mm f/2.8L II USM', 1),
  ('Canon', 'EOS 5D Mark III', 'EF24-105mm f/4L IS USM', 24, 'Canon EF 24-105mm f/4L IS USM', 1),
  ('Canon', 'EOS 80D', 'EF-S18-135mm f/3.5-5.6 IS USM', 18, 'Canon EF-S 18-135mm f/3.5-5.6 IS USM', 1.605),
  ('Canon', 'EOS 5D Mark III', 'EF50mm f/1.4 USM', 50, 'Canon EF 50mm f/1.4 USM', 1),
  ('Canon', 'EOS R6', 'EF50mm f/1.4 USM', 50, 'Canon EF 50mm f/1.4 USM', 1),
  ('Canon', 'Canon EOS 5D Mark IV', 'EF70-200mm f/2.8L IS II USM +1.4x III', 280, _noLens, 0),
  ('Canon', 'EOS 5D Mark IV', 'EF70-200mm f/2.8L IS II USM', 135, 'Canon EF 70-200mm f/2.8L IS II USM', 1),
  (
    'Canon',
    'EOS 5D Mark III',
    'EF300mm f/2.8L IS II USM +1.4x III',
    420,
    'Canon EF 300mm f/2.8L IS II USM + EF 1.4x extender III',
    1,
  ),
  (
    'Canon',
    'EOS 5D Mark III',
    'EF300mm f/2.8L IS II USM',
    420,
    'Canon EF 300mm f/2.8L IS II USM + EF 1.4x extender III',
    1,
  ),
  ('Canon', 'EOS 70D', '24-70mm', 35, _noLens, 0),
  ('Canon', 'EOS 70D', '18-250mm', 35, _noLens, 0),
  ('Canon', 'EOS 5D Mark III', '24-70mm F2.8 DG OS HSM | Art 017', 35, 'Sigma 24-70mm F2.8 DG OS HSM | Art 017', 1),
  ('Canon', 'EOS 5D Mark III', '35mm F1.4 DG HSM | Art 012', 35, 'Sigma 35mm f/1.4 DG HSM | A', 1),
  (
    'Canon',
    'EOS 5D Mark III',
    '150-600mm F5-6.3 DG OS HSM | Contemporary 015',
    300,
    'Sigma 150-600mm f/5-6.3 DG OS HSM | C',
    1,
  ),
  ('Canon', 'EOS 5D Mark III', '150-600mm F5-6.3 DG OS HSM | Sports 014', 300, _noLens, 0),
  ('Canon', 'EOS 80D', '50-100mm F1.8 DC HSM | Art 016', 50, 'Sigma 50-100mm f/1.8 DC HSM Art', 1.534),
  ('Canon', 'EOS 5D Mark III', 'TAMRON SP 24-70mm F/2.8 Di VC USD A007', 35, 'Tamron SP 24-70mm f/2.8 Di VC USD', 1),
  ('Nikon', 'Z 6', 'NIKKOR Z 24-70mm f/4 S', 24, 'Nikkor Z 24-70mm f/4 S', 1),
  ('Nikon', 'Z 6_2', 'NIKKOR Z 24-70mm f/2.8 S', 24, 'Nikkor Z 24-70mm f/2.8 S', 1),
  ('Nikon', 'Z 6II', 'NIKKOR Z 24-70mm f/2.8 S', 24, 'Nikkor Z 24-70mm f/2.8 S', 1),
  ('Nikon', 'Z 7', 'NIKKOR Z 50mm f/1.8 S', 50, 'Nikkor Z 50mm f/1.8 S', 1),
  ('NIKON CORPORATION', 'NIKON Z 6_2', 'NIKKOR Z 24-70mm f/2.8 S', 24, 'Nikkor Z 24-70mm f/2.8 S', 1),
  ('Nikon', 'D750', '24.0-120.0 mm f/4.0', 24, 'Nikon AF-S Nikkor 24-120mm f/4G ED VR 170', 1),
  ('NIKON CORPORATION', 'NIKON D850', '24.0-70.0 mm f/2.8', 24, _noLens, 0),
  ('Nikon', 'D750', '50.0 mm f/1.8', 50, _noLens, 0),
  ('Nikon', 'D750', '70.0-200.0 mm f/2.8', 135, _noLens, 0),
  ('Nikon', 'D750', '35.0 mm f/1.8', 35, _noLens, 0),
  ('Nikon', 'Z 6', '24.0-70.0 mm f/2.8', 24, _noLens, 0),
  ('Nikon', 'D7500', '18.0-140.0 mm f/3.5-5.6', 18, 'Nikon AF-S DX Nikkor 18-140mm f/3.5-5.6G ED VR', 1.523),
  ('Nikon', 'D7500', '18-140mm f/3.5-5.6', 18, 'Nikon AF-S DX Nikkor 18-140mm f/3.5-5.6G ED VR', 1.523),
  ('Sony', 'ILCE-7M3', 'FE 24-105mm F4 G OSS', 24, 'FE 24-105mm f/4 G OSS', 1),
  ('Sony', 'ILCE-7M3', 'FE 24-70mm F2.8 GM', 24, 'FE 24-70mm f/2.8 GM', 1),
  ('Sony', 'ILCE-7M4', 'FE 35mm F1.8', 35, 'FE 35mm f/1.8', 1),
  ('Sony', 'ILCE-7M3', 'FE 28-70mm F3.5-5.6 OSS', 28, 'FE 28-70mm f/3.5-5.6 OSS', 1),
  ('Sony', 'ILCE-6400', 'E 18-135mm F3.5-5.6 OSS', 18, 'E 18-135mm f/3.5-5.6 OSS', 1.534),
  ('Sony', 'ILCE-6400', 'E PZ 16-50mm F3.5-5.6 OSS', 16, 'E PZ 16-50mm f/3.5-5.6 OSS I/II', 1.534),
  ('Sony', 'DSC-RX100M3', '24-70mm F1.8-2.8', 8.8, 'DSC-RX100 III & compatibles', 2.73),
  ('Sony', 'DSC-RX100M7', '24-200mm F2.8-4.5', 9, 'DSC-RX100 VI & compatibles', 2.66),
  ('Sony', 'DSC-RX10M4', '24-600mm F2.4-4.0', 8.8, 'Sony RX10III & compatibles', 2.73),
  ('Fujifilm', 'X-T3', 'XF18-55mmF2.8-4 R LM OIS', 18, 'XF18-55mmF2.8-4 R LM OIS', 1.529),
  ('Fujifilm', 'X-T4', 'XF16-55mmF2.8 R LM WR', 16, 'XF16-55mmF2.8 R LM WR', 1.529),
  ('Fujifilm', 'X-T5', 'XF35mmF1.4 R', 35, 'XF35mmF1.4 R', 1.529),
  ('Fujifilm', 'X100V', '', 23, 'X100V & compatibles', 1.53),
  ('Fujifilm', 'X100F', '----', 23, 'X100 & compatibles (Standard)', 1.523),
  ('Panasonic', 'DC-S5', 'LUMIX S 20-60/F3.5-5.6', 20, 'Lumix S 20-60/F3.5-5.6', 1),
  ('Panasonic', 'DC-GH5', 'LUMIX G VARIO 12-35/F2.8', 12, 'Lumix G X Vario 12-35mm f/2.8 Asph. Power OIS', 2),
  ('Panasonic', 'DMC-GX85', 'LUMIX G VARIO 12-32/F3.5-5.6', 12, 'Lumix G Vario 12-32mm f/3.5-5.6 Asph. Mega OIS', 2),
  ('Olympus', 'E-M1 Mark II', 'OLYMPUS M.12-40mm F2.8', 12, 'Olympus M.Zuiko Digital ED 12-40mm f/2.8 Pro', 2),
  (
    'OLYMPUS CORPORATION',
    'E-M1MarkII',
    'OLYMPUS M.12-40mm F2.8',
    12,
    'Olympus M.Zuiko Digital ED 12-40mm f/2.8 Pro',
    2,
  ),
  (
    'Olympus',
    'E-M10 Mark II',
    'OLYMPUS M.14-42mm F3.5-5.6 EZ',
    14,
    'Olympus M.Zuiko Digital ED 14-42mm f/3.5-5.6 EZ',
    2,
  ),
  ('OM Digital Solutions', 'OM-1', 'OM 12-40mm F2.8 II', 12, _noLens, 0),
  ('OM Digital', 'OM-1', 'OLYMPUS M.12-40mm F2.8', 12, 'Olympus M.Zuiko Digital ED 12-40mm f/2.8 Pro', 2),
  ('Sony', 'ILCE-7M3', '28-75mm F2.8 G2', 28, 'Tamron E 28-75mm F/2.8 Di III VXD G2 A063Z', 1),
  ('Sony', 'ILCE-7M3', 'E 28-75mm F2.8-2.8', 28, 'E 28-75mm F2.8-2.8', 1),
  ('Sony', 'ILCE-7M4', '24-70mm F2.8 DG DN | Art 019', 24, '24-70mm F2.8 DG DN | Art 019', 1),
  (
    'Pentax',
    'K-3',
    'smc PENTAX-DA 18-135mm F3.5-5.6 ED AL [IF] DC WR',
    18,
    'smc Pentax-DA 18-135mm f/3.5-5.6 ED AL IF DC WR',
    1.53,
  ),
  (
    'RICOH IMAGING COMPANY, LTD.',
    'PENTAX K-1',
    'HD PENTAX-D FA 28-105mm F3.5-5.6 ED DC WR',
    28,
    'HD Pentax-D FA 28-105mm f/3.5-5.6 ED DC WR',
    1,
  ),
  ('Ricoh', 'GR III', 'GR LENS 18.3mm F2.8', 18.3, 'Ricoh GR III & compatibles + GW-4', 1.53),
  (
    'RICOH IMAGING COMPANY, LTD.',
    'RICOH GR III',
    'GR LENS 18.3mm F2.8',
    18.3,
    'Ricoh GR III & compatibles + GW-4',
    1.53,
  ),
  ('Leica', 'Q2', 'SUMMILUX 1:1.7/28 ASPH.', 28, 'LEICA Q2 & compatibles', 1),
  ('Leica', 'SL2', 'Vario-Elmarit-SL 1:2.8-4/24-90 ASPH.', 24, 'Vario-Elmarit-SL 1:2.8-4/24-90 ASPH.', 1),
  ('Sony', 'ILCE-7M3', 'ZEISS Batis 2/25', 25, 'ZEISS Batis 2/25', 1),
  ('Olympus', 'E-M1 Mark II', 'OLYMPUS M.40-150mm F2.8', 150, 'OLYMPUS M.40-150mm F2.8', 2),
  ('Olympus', 'E-M1 Mark II', 'M.40-150mm F2.8 + MC-14', 210, 'M.40-150mm F2.8 + MC-14', 2),
  ('DJI', 'FC3582', '', 6.7, 'FC3582 & compatibles', 3.6),
  ('Hasselblad', 'L2D-20c', '', 12.29, 'L2D-20c & compatibles', 1.953),
  ('Xiaomi', '2211133C', 'Xiaomi 13 back camera 5.4mm f/1.8', 5.4, _noCamera, 0),
  ('Apple', 'iPhone 13 Pro', 'iPhone 13 Pro back triple camera 5.7mm f/1.5', 5.7, _noCamera, 0),
  ('Google', 'Pixel 6', '', 6.81, _noCamera, 0),
  ('SIGMA', 'SIGMA fp', '28-70mm F2.8 DG DN | Contemporary 021', 28, '28-70mm F2.8 DG DN | Contemporary 021', 1),
  ('Canon', 'EOS R5', '0.0mm f/0.0', 50, _noLens, 0),
  ('Sony', 'ILCE-7M3', 'DT 0mm F0 SAM', 50, _noLens, 0),
  ('Sony', 'ILCE-7M3', '----', 50, _noLens, 0),
];

void main() {
  late final LensfunData db;
  setUpAll(() async => db = await readLensfunDir('assets/lensfun/data/db'));

  test('camera and lens names as each maker writes them', () {
    final wrong = <String>[];
    for (final (make, model, name, focal, want, crop) in _names) {
      final camera = findLensfunCamera(db, make, model);
      final lens = camera == null ? null : findLensfunLens(db, camera, [name], focal.toDouble());
      final got = camera == null ? _noCamera : lens?.models.first ?? _noLens;
      if (got != want || (lens?.crop ?? 0) != crop) wrong.add('$model "$name" → $got ${lens?.crop ?? ''}, want $want');
    }
    expect(wrong, isEmpty, reason: wrong.join('\n'));
  });

  test('several names are tried in order: the next one is used when one is not recognized', () {
    final camera = findLensfunCamera(db, 'Sony', 'ILCE-7M3')!;
    String? find(List<String> names) => findLensfunLens(db, camera, names, 24)?.models.first;
    expect(find(['----', 'FE 24-70mm F2.8 GM']), 'FE 24-70mm f/2.8 GM');
    expect(find(['FE 24-105mm F4 G OSS', 'FE 24-70mm F2.8 GM']), 'FE 24-105mm f/4 G OSS');
    expect(find(const []), isNull);
  });

  test('a lens whose range does not include the focal length of the shot does not match', () {
    final camera = findLensfunCamera(db, 'Canon', 'EOS 5D Mark III')!;
    LensfunLens? find(String name, double focal) => findLensfunLens(db, camera, [name], focal);
    expect(find('EF24-105mm f/4L IS USM', 105), isNotNull);
    expect(find('EF24-105mm f/4L IS USM', 107), isNotNull, reason: '±3 %');
    expect(find('EF24-105mm f/4L IS USM', 150), isNull);
    expect(find('EF24-105mm f/4L IS USM', 0), isNull, reason: 'a zoom lens needs the focal length to pick a calibration');
    expect(find('EF50mm f/1.4 USM', 0), isNotNull, reason: 'a prime lens does not');
  });

  test("a calibration made on a smaller sensor than the camera's is not used", () {
    // A lens calibrated only on APS-C, mounted on a full-frame camera: the corners have no
    // calibration.
    LensfunLens? find(String model) =>
        findLensfunLens(db, findLensfunCamera(db, 'Canon', model)!, ['50-100mm F1.8 DC HSM | Art 016'], 50);
    expect(find('EOS 80D'), isNotNull);
    expect(find('EOS 5D Mark III'), isNull);
  });

  test('focal length and aperture in a name', () {
    const cases = <String, LensNumbers>{
      'Tamron SP AF 90mm f/2.8 Di Macro 1:1': (minFocal: 90, maxFocal: 90, aperture: 2.8),
      'D-Xenon 1:4-5.6 50-200mm AL': (minFocal: 50, maxFocal: 200, aperture: 4),
      '1 Nikkor AW 11-27.5mm f/3.5-5.6': (minFocal: 11, maxFocal: 27.5, aperture: 3.5),
      'XF 35mm f/1.4 R': (minFocal: 35, maxFocal: 35, aperture: 1.4),
      'Fotasy M3517 35mm f/1.7': (minFocal: 35, maxFocal: 35, aperture: 1.7),
      'Vivitar Series One 70-210mm 1:3.5 SN 22...': (minFocal: 70, maxFocal: 210, aperture: 3.5),
      'MC MTO 11CA 10/1000': (minFocal: 1000, maxFocal: 1000, aperture: 10),
      'Foo 8912 DX F90 AL': (minFocal: 0, maxFocal: 0, aperture: 0),
      'Vario-Elmarit-SL 1:2.8-4/24-90 ASPH.': (minFocal: 24, maxFocal: 90, aperture: 2.8),
      'LUMIX S 20-60/F3.5-5.6': (minFocal: 20, maxFocal: 60, aperture: 3.5),
      'ZEISS Batis 2/25': (minFocal: 25, maxFocal: 25, aperture: 2),
      'XF18-55mmF2.8-4 R LM OIS': (minFocal: 18, maxFocal: 55, aperture: 2.8),
      '24.0-70.0 mm f/2.8': (minFocal: 24, maxFocal: 70, aperture: 2.8),
    };
    for (final MapEntry(key: name, value: want) in cases.entries) {
      expect(lensNumbers(name), want, reason: name);
    }
  });

  test('splitting a name into words', () {
    expect(lensWords('Canon EF 24-105mm f/4.0L IS USM'), ['105', '24', '4', 'canon', 'ef', 'is', 'l', 'mm', 'usm']);
    expect(lensWords('XF18-55mmF2.8-4 R LM OIS'), lensWords('xf 18-55mm f/2.8-4 r lm ois'));
    expect(lensWords('Объектив 58mm f/2'), containsAll(['объектив', '58', 'mm', '2']));
    expect(lensWords('----'), isEmpty);
    expect(lensWords(''), isEmpty);
  });

  test('variants of a name, in the order they are tried', () {
    expect(lensSpellings('24-70mm F2.8 DG OS HSM | Art 017'), [
      '24-70mm F2.8 DG OS HSM | Art 017',
      '24-70mm F2.8 DG OS HSM Art',
      '24-70mm F2.8 DG OS HSM A',
    ]);
    expect(lensSpellings('TAMRON SP 24-70mm F/2.8 Di VC USD A007'), [
      'TAMRON SP 24-70mm F/2.8 Di VC USD A007',
      'TAMRON SP 24-70mm F/2.8 Di VC USD',
    ]);
    expect(lensSpellings('EF50mm f/1.4 USM'), ['EF50mm f/1.4 USM']);
  });
}
