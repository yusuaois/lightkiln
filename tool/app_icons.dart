// Draws the app icon for all platforms, and its other colors for Android, iOS and Windows. Run this after a change, and
// commit the files it writes:
//
//   fvm flutter test tool/app_icons.dart
//
// The logos in docs have the same shapes and colors, but are not drawn here.
import 'dart:io';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:lightkiln/state/icon_style_state.dart';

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
({List<String> blades, List<String> light, List<String> background}) _colors(IconStyle style) => switch (style) {
  IconStyle.fire => (
    blades: ['#D9471B', '#942124', '#BA2C22', '#ED6F00', '#FABB41', '#F69200'],
    light: ['#FFFEF6', '#FFE79A'],
    background: ['#36161B', '#16090C'],
  ),
  IconStyle.terracotta => (
    blades: ['#F3DEC6', '#E3C5A6', '#EFD6BA', '#F9EBD9', '#FFFAF0', '#F6E4CF'],
    light: ['#FFF3D2', '#FFBC52'],
    background: ['#C25D39', '#8E3B21'],
  ),
  IconStyle.navy => (
    blades: ['#4972C0', '#3057A3', '#4069B6', '#6591E1', '#95BBFF', '#5781D1'],
    light: ['#FFF0CC', '#FF9D3C'],
    background: ['#1A3059', '#0A1328'],
  ),
  IconStyle.celadon => (
    blades: ['#60998F', '#457E74', '#579086', '#7BB5AB', '#A4DFD4', '#6FA89E'],
    light: ['#FFF8E3', '#F8CC6C'],
    background: ['#214742', '#0E2221'],
  ),
  IconStyle.purple => (
    blades: ['#806BA5', '#665189', '#77629B', '#9E89C5', '#C6B1F0', '#8E7AB5'],
    light: ['#FFF3D6', '#F7BF5E'],
    background: ['#312849', '#151020'],
  ),
  IconStyle.charcoal => (
    blades: ['#45484C', '#303337', '#3D4044', '#616368', '#83868B', '#53555A'],
    light: ['#FFE9B5', '#FF8F1F'],
    background: ['#FAFAF9', '#DCDEE1'],
  ),
  IconStyle.mono => (
    blades: List.filled(6, '#1C1D20'),
    light: [], // The background shows through.
    background: ['#FFFFFF', '#E9EAEC'],
  ),
};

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

    // Android 7. Later versions put the foreground on the background and cut the shape themselves.
    for (final (density, size) in [('m', 48), ('h', 72), ('xh', 96), ('xxh', 144), ('xxxh', 192)]) {
      await _png('$_res/mipmap-${density}dpi/launcher_icon.png', size);
    }
    for (final style in IconStyle.values) {
      final suffix = style.index == 0 ? '' : '_${style.name}';
      final sizes = [
        for (final size in [16, 20, 24, 32, 40, 48, 64, 256]) await _draw(size, style: style),
      ];
      File('windows/runner/resources/app_icon$suffix.ico').writeAsBytesSync(img.IcoEncoder().encodeImages(sizes));
      await _png(style.asset, 192, style: style);
      await _png(style.smallAsset, 40, style: style);
      if (style.index > 0) {
        await _png('$_res/mipmap-xxxhdpi/launcher_icon$suffix.png', 192, style: style);
        await _iosStyle(style);
      }
      _xml('mipmap-anydpi-v26/launcher_icon$suffix', _adaptive(style));
    }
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

/// Xcode makes the smaller sizes from one large image.
Future<void> _iosStyle(IconStyle style) async {
  final folder = Directory('ios/Runner/Assets.xcassets/AppIcon-${style.name}.appiconset')..createSync();
  await _png('${folder.path}/icon.png', 1024, style: style, square: true);
  File('${folder.path}/Contents.json').writeAsStringSync('''
{
  "images" : [
    {
      "filename" : "icon.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
''');
}

const _android = 'http://schemas.android.com/apk/res/android';

String _adaptive(IconStyle style) {
  final (:blades, :light, :background) = _colors(style);
  return '''
<adaptive-icon xmlns:android="$_android" xmlns:aapt="http://schemas.android.com/aapt">
    <background>
        <shape>
            <gradient android:angle="270" android:startColor="${background[0]}" android:endColor="${background[1]}" />
        </shape>
    </background>
    <foreground>
        <vector android:width="108dp" android:height="108dp" android:viewportWidth="108" android:viewportHeight="108">
            <group android:translateX="54" android:translateY="52.5" android:scaleX=".43" android:scaleY=".43">
${[for (var i = 0; i < 6; i++) '                <path android:fillColor="${blades[i]}" android:pathData="${_large[i]}" />'].join('\n')}
${light.isEmpty ? '' : '''
                <path android:pathData="${_large[6]}">
                    <aapt:attr name="android:fillColor">
                        <gradient android:type="radial" android:centerX="0" android:centerY="0"
                            android:gradientRadius="23" android:startColor="${light[0]}" android:endColor="${light[1]}" />
                    </aapt:attr>
                </path>
'''}            </group>
        </vector>
    </foreground>
    <monochrome>
        <inset android:drawable="@drawable/ic_notification" android:inset="28%" />
    </monochrome>
</adaptive-icon>''';
}

void _xml(String name, String content) =>
    File('$_res/$name.xml').writeAsStringSync('<?xml version="1.0" encoding="utf-8"?>\n$content\n');

Color _color(String hex) => Color(int.parse(hex.replaceFirst('#', 'FF'), radix: 16));

List<String> _pngs(String folder) => [
  for (final f in Directory(folder).listSync())
    if (f.path.endsWith('.png')) f.path.replaceAll('\\', '/'),
];

Future<void> _png(
  String file,
  int size, {
  IconStyle style = IconStyle.fire,
  double margin = 0,
  bool square = false,
}) async {
  final image = await _draw(size, style: style, margin: margin, square: square);
  File(file).writeAsBytesSync(img.encodePng(square ? image.convert(numChannels: 3) : image, level: 9));
}

/// Draws the icon with [size] pixels. The [margin] is a part of the size.
Future<img.Image> _draw(int size, {required IconStyle style, double margin = 0, bool square = false}) async {
  final (:blades, :light, :background) = _colors(style);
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
    Paint()..shader = Gradient.linear(tile.topCenter, tile.bottomCenter, background.map(_color).toList()),
  );
  canvas.translate(tile.center.dx, tile.center.dy);
  canvas.scale(tile.width * (small ? .0073 : .0066));
  final paths = small ? _small : _large;
  for (var i = 0; i < 6; i++) {
    canvas.drawPath(_path(paths[i]), Paint()..color = _color(blades[i]));
  }
  if (light.isNotEmpty) {
    canvas.drawPath(_path(paths[6]), Paint()..shader = Gradient.radial(Offset.zero, 23, light.map(_color).toList()));
  }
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
