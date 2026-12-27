// Draws the app icon for all platforms. Run this after a change, and commit the files it writes:
//
//   fvm flutter test tool/app_icons.dart
//
// The logos in docs have the same shapes and colors, but are not drawn here.
import 'dart:io';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

/// The six blades and the opening between them. The arch is 100 high, with its middle at zero.
const _large = [
  'M21.5 3.03L48.62 50L-5.62 50Z',
  'M8.33 20.25L-8.85 50L-50.23 50L-50.23 20.25Z',
  'M-13.17 17.45L-50.23 17.45L-50.23 0.23A50.23 50.23 0 0 1 -40.37 -29.66Z',
  'M-21.5 -2.57L-38.51 -32.02A50.23 50.23 0 0 1 5.7 -49.68Z',
  'M-8.33 -19.79L8.68 -49.24A50.23 50.23 0 0 1 46.07 -19.79Z',
  'M13.17 -16.99L47.19 -16.99A50.23 50.23 0 0 1 50.23 0.23L50.23 47.2Z',
  'M19.88 0.23L9.94 17.45L-9.94 17.45L-19.88 0.23L-9.94 -16.99L9.94 -16.99Z',
];

/// The same with wider gaps, for icons of up to 48 pixels.
const _small = [
  'M22.79 4.43L49.1 50L-3.52 50Z',
  'M7.76 22.07L-8.37 50L-50.23 50L-50.23 22.07Z',
  'M-15.03 17.87L-50.23 17.87L-50.23 0.23A50.23 50.23 0 0 1 -41.53 -28.03Z',
  'M-22.79 -3.97L-38.79 -31.68A50.23 50.23 0 0 1 3.71 -49.86Z',
  'M-7.76 -21.6L8.24 -49.32A50.23 50.23 0 0 1 45.24 -21.6Z',
  'M15.03 -17.4L47.04 -17.4A50.23 50.23 0 0 1 50.23 0.23L50.23 43.57Z',
  'M20.37 0.23L10.18 17.87L-10.18 17.87L-20.37 0.23L-10.18 -17.4L10.18 -17.4Z',
];

/// Colors of the blades, of the light in the middle from inside to outside, and of the background from top to bottom.
const _blades = ['#D9471B', '#942124', '#BA2C22', '#ED6F00', '#FABB41', '#F69200'];
const _light = ['#FFFEF6', '#FFE79A'];
const _background = ['#36161B', '#16090C'];

const _res = 'android/app/src/main/res';

void main() {
  test('writes the app icons', () async {
    await _png('assets/icon/icon.png', 1024);

    // The sizes are in the file names. iOS wants no transparency and rounds the corners itself.
    for (final file in _pngs('ios/Runner/Assets.xcassets/AppIcon.appiconset')) {
      final [points, scale] = RegExp(r'x([\d.]+)@(\d)x').firstMatch(file)!.groups([1, 2]);
      await _png(file, (double.parse(points!) * int.parse(scale!)).round(), square: true);
    }
    for (final file in _pngs('macos/Runner/Assets.xcassets/AppIcon.appiconset')) {
      await _png(file, int.parse(RegExp(r'(\d+)\.png').firstMatch(file)![1]!), margin: .098);
    }

    final sizes = [
      for (final size in [16, 20, 24, 32, 40, 48, 64, 256]) await _draw(size),
    ];
    File('windows/runner/resources/app_icon.ico').writeAsBytesSync(img.IcoEncoder().encodeImages(sizes));

    // Android 7. Later versions put the foreground on the background and cut the shape themselves.
    for (final (density, size) in [('m', 48), ('h', 72), ('xh', 96), ('xxh', 144), ('xxxh', 192)]) {
      await _png('$_res/mipmap-${density}dpi/launcher_icon.png', size);
    }
    _xml('mipmap-anydpi-v26/launcher_icon', '''
<adaptive-icon xmlns:android="$_android">
    <background android:drawable="@drawable/launcher_background" />
    <foreground android:drawable="@drawable/launcher_foreground" />
    <monochrome>
        <inset android:drawable="@drawable/ic_notification" android:inset="28%" />
    </monochrome>
</adaptive-icon>''');
    _xml('drawable/launcher_background', '''
<shape xmlns:android="$_android">
    <gradient android:angle="270" android:startColor="${_background[0]}" android:endColor="${_background[1]}" />
</shape>''');
    _xml('drawable/launcher_foreground', '''
<vector xmlns:android="$_android" xmlns:aapt="http://schemas.android.com/aapt"
    android:width="108dp" android:height="108dp" android:viewportWidth="108" android:viewportHeight="108">
    <group android:translateX="54" android:translateY="52.5" android:scaleX=".43" android:scaleY=".43">
${[for (var i = 0; i < 6; i++) '        <path android:fillColor="${_blades[i]}" android:pathData="${_large[i]}" />'].join('\n')}
        <path android:pathData="${_large[6]}">
            <aapt:attr name="android:fillColor">
                <gradient android:type="radial" android:centerX="0" android:centerY="0" android:gradientRadius="23"
                    android:startColor="${_light[0]}" android:endColor="${_light[1]}" />
            </aapt:attr>
        </path>
    </group>
</vector>''');
    // One color. Android tints it.
    _xml('drawable/ic_notification', '''
<vector xmlns:android="$_android"
    android:width="24dp" android:height="24dp" android:viewportWidth="24" android:viewportHeight="24">
    <group android:translateX="12" android:translateY="12" android:scaleX=".2" android:scaleY=".2">
        <path android:fillColor="#FFFFFF" android:pathData="${_small.take(6).join()}" />
    </group>
</vector>''');
  });
}

const _android = 'http://schemas.android.com/apk/res/android';

void _xml(String name, String content) =>
    File('$_res/$name.xml').writeAsStringSync('<?xml version="1.0" encoding="utf-8"?>\n$content\n');

Color _color(String hex) => Color(int.parse(hex.replaceFirst('#', 'FF'), radix: 16));

List<String> _pngs(String folder) => [
  for (final f in Directory(folder).listSync())
    if (f.path.endsWith('.png')) f.path.replaceAll('\\', '/'),
];

Future<void> _png(String file, int size, {double margin = 0, bool square = false}) async {
  final image = await _draw(size, margin: margin, square: square);
  File(file).writeAsBytesSync(img.encodePng(square ? image.convert(numChannels: 3) : image, level: 9));
}

/// Draws the icon with [size] pixels. The [margin] is a part of the size.
Future<img.Image> _draw(int size, {double margin = 0, bool square = false}) async {
  final small = size <= 48;
  final recorder = PictureRecorder();
  final canvas = Canvas(recorder);
  final tile = (Offset.zero & Size.square(size.toDouble())).deflate(size * margin);
  final shape = RRect.fromRectAndRadius(tile, Radius.circular(square ? 0 : tile.width * .223));
  if (margin > 0) {
    // The shadow of icons on macOS.
    canvas.drawRRect(
      shape.shift(Offset(0, size * .01)),
      Paint()
        ..color = const Color(0x4D000000)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, size * .01),
    );
  }
  canvas.drawRRect(
    shape,
    Paint()..shader = Gradient.linear(tile.topCenter, tile.bottomCenter, _background.map(_color).toList()),
  );
  canvas.translate(tile.center.dx, tile.center.dy);
  canvas.scale(tile.width * (small ? .0073 : .0066));
  final paths = small ? _small : _large;
  for (var i = 0; i < 6; i++) {
    canvas.drawPath(_path(paths[i]), Paint()..color = _color(_blades[i]));
  }
  canvas.drawPath(_path(paths[6]), Paint()..shader = Gradient.radial(Offset.zero, 23, _light.map(_color).toList()));
  final image = await recorder.endRecording().toImage(size, size);
  final pixels = await image.toByteData(format: ImageByteFormat.rawStraightRgba);
  return img.Image.fromBytes(width: size, height: size, bytes: pixels!.buffer, numChannels: 4);
}

/// Reads the commands M, L, A and Z of an SVG path.
Path _path(String data) {
  final path = Path();
  for (final m in RegExp(r'([MLAZ])([^MLAZ]*)').allMatches(data)) {
    final n = [
      for (final v in m[2]!.split(' '))
        if (v.isNotEmpty) double.parse(v),
    ];
    switch (m[1]) {
      case 'M':
        path.moveTo(n[0], n[1]);
      case 'L':
        path.lineTo(n[0], n[1]);
      case 'A':
        path.arcToPoint(Offset(n[5], n[6]), radius: Radius.circular(n[0]), largeArc: n[3] == 1, clockwise: n[4] == 1);
      default:
        path.close();
    }
  }
  return path;
}
