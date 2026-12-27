import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/color/srgb_lut.dart';

/// 照片里带的颜色配置（ICC）到 sRGB 的换算。
///
/// 只认「曲线加矩阵」的 RGB 配置（Display P3、Adobe RGB、ProPhoto RGB……）和只有一条曲线的灰度配置；
/// 查表的（有 `A2B0`）、CMYK 的不认，照片按 sRGB 显示。
///
/// 没有带配置的 JPEG，EXIF 里 `ColorSpace` 是 0xFFFF（没有校准）、互通标记是 `R03` 的，是 DCF 的可选色彩空间，
/// 按 Adobe RGB (1998) 换算。
///
/// 一个像素：三个通道各自按曲线变成线性光，乘矩阵到线性 sRGB，截到 0–1，再按 sRGB 编码。
/// 配置里的 XYZ 都是 D50 的，所以矩阵也用 D50 的 sRGB
final class IccToSrgb {
  /// 每个通道的每一级，给线性 sRGB 的三个通道各加多少光：[通道 × 768 + 级 × 3 + 结果的通道]
  final Int32List _light;

  /// [_light] 里的 1.0
  static const _one = 65535 << 8;

  /// 依据是文件里带的配置。引擎解码时只照带着的配置换算
  final bool embedded;

  IccToSrgb._(this._light, {required this.embedded});

  /// XYZ（D50）→ 线性 sRGB，一行是一个通道
  static const _fromXyz = [
    [3.1338561, -1.6168667, -0.4906146],
    [-0.9787684, 1.9161415, 0.0334540],
    [0.0719453, -0.2289914, 1.4052427],
  ];

  /// Adobe RGB (1998)：伽马 563/256，红、绿、蓝的 XYZ（D50）
  static const _adobeGamma = 563 / 256;
  static const _adobeXyz = [0.60974, 0.31111, 0.01947, 0.20528, 0.62567, 0.06087, 0.14919, 0.06322, 0.74457];

  /// 照片文件 [file]（JPEG、PNG、TIFF、WebP）要的换算。不用换算的为 null：没有带配置也没有标着 Adobe RGB，
  /// 带的就是 sRGB，或者配置坏了、不认得。带着配置的只看配置
  static IccToSrgb? of(Uint8List file) {
    try {
      final icc = embeddedIcc(file);
      final Int32List? light;
      if (icc != null) {
        light = _read(ByteData.sublistView(icc));
      } else if (_taggedAdobeRgb(file)) {
        light = _table(List.filled(3, (x) => math.pow(x, _adobeGamma).toDouble()), _adobeXyz);
      } else {
        light = null;
      }
      if (light == null) return null;
      final result = IccToSrgb._(light, embedded: icc != null);
      return result._isSrgb ? null : result;
    } catch (_) {
      return null; // 截断的、写坏的：读到了外面，或者算出来不是数
    }
  }

  static Int32List? _read(ByteData icc) {
    final gray = _text(icc, 16) == 'GRAY';
    if (_text(icc, 36) != 'acsp' || _text(icc, 20) != 'XYZ ' || !gray && _text(icc, 16) != 'RGB ') return null;
    // 标签表：名字、位置、长度
    ByteData? tag(String name) {
      for (var at = 132, left = icc.getUint32(128); left > 0; at += 12, left--) {
        if (_text(icc, at) != name) continue;
        final start = icc.getUint32(at + 4);
        return ByteData.sublistView(icc, start, start + icc.getUint32(at + 8));
      }
      return null;
    }

    if (tag('A2B0') != null) return null;
    return _table(
      [for (final c in 'rgb'.split('')) _curve(tag(gray ? 'kTRC' : '${c}TRC')!)],
      [
        if (!gray)
          for (final c in 'rgb'.split(''))
            for (var i = 0; i < 3; i++) tag('${c}XYZ')!.getInt32(8 + i * 4) / 65536,
      ],
    );
  }

  /// 三个通道的曲线 [curves] 和红、绿、蓝的 XYZ [xyz]（灰度的没有）算成 [_light]；算不成的为 null
  static Int32List? _table(List<double Function(double)> curves, List<double> xyz) {
    final gray = xyz.isEmpty;
    final levels = [
      for (final curve in curves) [for (var v = 0; v < 256; v++) curve(v / 255).clamp(0.0, 1.0)],
    ];
    if (levels.any((l) => l.first >= l.last)) return null;

    final light = Int32List(3 * 768);
    for (var out = 0; out < 3; out++) {
      final row = [
        for (var c = 0; c < 3; c++)
          if (gray)
            c == out ? 1.0 : 0.0
          else
            _fromXyz[out][0] * xyz[c * 3] + _fromXyz[out][1] * xyz[c * 3 + 1] + _fromXyz[out][2] * xyz[c * 3 + 2],
      ];
      // 三个通道一样多是白，白对着白：除掉零头，灰的换算完三个通道仍然相等
      final white = row[0] + row[1] + row[2];
      if (white < 0.5 || white > 2) return null;
      for (var c = 0; c < 3; c++) {
        for (var v = 0; v < 256; v++) {
          light[c * 768 + v * 3 + out] = (row[c] / white * levels[c][v] * _one).round();
        }
      }
    }
    return light;
  }

  static String _text(ByteData icc, int at) => String.fromCharCodes(Uint8List.sublistView(icc, at, at + 4));

  /// 一条曲线：编码值 0–1 → 线性光 0–1
  static double Function(double) _curve(ByteData tag) {
    if (_text(tag, 0) == 'curv') {
      final count = tag.getUint32(8);
      if (count == 0) return (x) => x;
      if (count == 1) {
        final gamma = tag.getUint16(12) / 256;
        return (x) => math.pow(x, gamma).toDouble();
      }
      double at(int i) => tag.getUint16(12 + i * 2) / 65535;
      return (x) {
        final i = math.min((x * (count - 1)).floor(), count - 2);
        return at(i) + (at(i + 1) - at(i)) * (x * (count - 1) - i);
      };
    }
    if (_text(tag, 0) != 'para') throw const FormatException('curve');
    // x ≥ d：(a·x + b)^g + e，x < d：c·x + f
    final p = [for (var at = 12; at + 4 <= tag.lengthInBytes; at += 4) tag.getInt32(at) / 65536];
    final (g, a, b, c, d, e, f) = switch (tag.getUint16(8)) {
      0 => (p[0], 1.0, 0.0, 0.0, 0.0, 0.0, 0.0),
      1 => (p[0], p[1], p[2], 0.0, -p[2] / p[1], 0.0, 0.0),
      2 => (p[0], p[1], p[2], 0.0, -p[2] / p[1], p[3], p[3]),
      3 => (p[0], p[1], p[2], p[3], p[4], 0.0, 0.0),
      4 => (p[0], p[1], p[2], p[3], p[4], p[5], p[6]),
      _ => throw const FormatException('curve'),
    };
    return (x) => x >= d ? math.pow(a * x + b, g) + e : c * x + f;
  }

  /// 就是 sRGB：每个通道的每一级都差不到一级，三原色的光差不到千分之一。原色看没有截断的：
  /// Display P3 的纯红、纯绿、纯蓝截断之后和 sRGB 的一样
  bool get _isSrgb {
    for (var c = 0; c < 3; c++) {
      for (var out = 0; out < 3; out++) {
        if ((_light[c * 768 + 765 + out] / _one - (c == out ? 1 : 0)).abs() > 0.001) return false;
      }
      for (var v = 0; v < 256; v++) {
        if ((srgbEncode(_light[c * 768 + v * 3 + c] / _one) * 255 - v).abs() >= 1) return false;
      }
    }
    return true;
  }

  /// 就地换算 [rgba]（8 位，预乘的）
  void apply(Uint8List rgba) {
    final light = _light, encode = srgbLut16To8;
    int code(int sum) => encode[sum <= 0 ? 0 : (sum >= _one ? 65535 : sum >> 8)];
    for (var i = 0; i + 3 < rgba.length; i += 4) {
      final a = rgba[i + 3];
      if (a == 0) continue;
      var r = rgba[i], g = rgba[i + 1], b = rgba[i + 2];
      if (a != 255) {
        r = math.min((r * 255 + (a >> 1)) ~/ a, 255);
        g = math.min((g * 255 + (a >> 1)) ~/ a, 255);
        b = math.min((b * 255 + (a >> 1)) ~/ a, 255);
      }
      r = r * 3;
      g = g * 3 + 768;
      b = b * 3 + 1536;
      final red = code(light[r] + light[g] + light[b]);
      final green = code(light[r + 1] + light[g + 1] + light[b + 1]);
      final blue = code(light[r + 2] + light[g + 2] + light[b + 2]);
      rgba[i] = a == 255 ? red : (red * a + 127) ~/ 255;
      rgba[i + 1] = a == 255 ? green : (green * a + 127) ~/ 255;
      rgba[i + 2] = a == 255 ? blue : (blue * a + 127) ~/ 255;
    }
  }
}

/// 「曲线加矩阵」的配置最多几百 KB（三条 65536 级的曲线）；再大的是查表的
const _maxIcc = 1 << 20;

/// 照片文件里的颜色配置，原样取出来；没有时为 null。写坏的文件会抛 [RangeError] 或 [FormatException]
Uint8List? embeddedIcc(Uint8List file) {
  if (file.length < 16) return null;
  final data = ByteData.sublistView(file);
  String text(int at, int length) => String.fromCharCodes(file, at, at + length);

  // JPEG：APP2 里 `ICC_PROFILE\0`、第几段（从 1 数）、一共几段、内容；各段的次序不一定对
  if (data.getUint16(0) == 0xFFD8) {
    final parts = <int, Uint8List>{};
    var count = 0;
    for (final (marker, body) in _jpegSegments(file)) {
      if (marker != 0xE2 || body.length < 14 || String.fromCharCodes(body, 0, 12) != 'ICC_PROFILE\u0000') continue;
      parts[body[12]] = Uint8List.sublistView(body, 14);
      count = body[13];
    }
    final icc = BytesBuilder();
    for (var i = 1; i <= count; i++) {
      final part = parts[i];
      if (part == null || icc.length > _maxIcc) return null;
      icc.add(part);
    }
    return count == 0 ? null : icc.takeBytes();
  }

  // PNG：一块是长度、名字、内容、校验。`iCCP` 在图像数据之前，内容是名字、\0、压缩方式、zlib
  if (text(1, 3) == 'PNG') {
    for (var at = 8; text(at + 4, 4) != 'IDAT'; at += 12 + data.getUint32(at)) {
      if (text(at + 4, 4) != 'iCCP') continue;
      final chunk = Uint8List.sublistView(file, at + 8, at + 8 + data.getUint32(at));
      final zipped = Uint8List.sublistView(chunk, chunk.indexOf(0) + 2);
      final inflate = RawZLibFilter.inflateFilter()..process(zipped, 0, zipped.length);
      final icc = BytesBuilder(copy: false);
      for (var part = inflate.processed(); part != null; part = inflate.processed()) {
        icc.add(part);
        if (icc.length > _maxIcc) return null;
      }
      return icc.takeBytes();
    }
    return null;
  }

  // WebP：一块是名字、长度、内容，补成偶数
  if (text(0, 4) == 'RIFF' && text(8, 4) == 'WEBP') {
    for (var at = 12; at + 8 <= file.length;) {
      final length = data.getUint32(at + 4, Endian.little);
      if (text(at, 4) == 'ICCP') return Uint8List.sublistView(file, at + 8, at + 8 + length);
      at += 8 + length + (length & 1);
    }
    return null;
  }

  // TIFF：第一张目录里的标签 34675
  final endian = switch (text(0, 2)) {
    'II' => Endian.little,
    'MM' => Endian.big,
    _ => null,
  };
  if (endian == null || data.getUint16(2, endian) != 42) return null;
  final first = data.getUint32(4, endian);
  for (var i = 0; i < data.getUint16(first, endian); i++) {
    final at = first + 2 + i * 12;
    if (data.getUint16(at, endian) != 34675) continue;
    final offset = data.getUint32(at + 8, endian);
    return Uint8List.sublistView(file, offset, offset + data.getUint32(at + 4, endian));
  }
  return null;
}

/// JPEG 图像数据之前的各段：标记和内容（长度那两个字节之后的）
Iterable<(int, Uint8List)> _jpegSegments(Uint8List file) sync* {
  for (var at = 2; ;) {
    // 标记是 0xFF（可以重复）后面跟一个不是 0 的字节
    while (file[at] != 0xFF) {
      at++;
    }
    while (file[at] == 0xFF) {
      at++;
    }
    final marker = file[at++];
    if (marker == 0) continue;
    if (marker == 0xDA || marker == 0xD9) return;
    final length = math.max(2, file[at] << 8 | file[at + 1]);
    final end = at + length;
    yield (marker, Uint8List.sublistView(file, at + 2, end));
    at = end;
  }
}

/// [file] 是 JPEG，EXIF 里 `ColorSpace`（0xA001）是 0xFFFF，互通目录里的标记（1）是 `R03`。
/// EXIF 目录 → 0x8769 → 那张目录里的 0xA005 → 互通目录
bool _taggedAdobeRgb(Uint8List file) {
  if (file.length < 4 || file[0] != 0xFF || file[1] != 0xD8) return false;
  for (final (marker, body) in _jpegSegments(file)) {
    if (marker != 0xE1 || body.length < 14 || String.fromCharCodes(body, 0, 6) != 'Exif\u0000\u0000') continue;
    final data = ByteData.sublistView(body, 6);
    final endian = data.getUint16(0) == 0x4D4D ? Endian.big : Endian.little;
    // 目录 [ifd] 里标签 [tag] 的值在哪里
    int? value(int? ifd, int tag) {
      if (ifd == null) return null;
      for (var at = ifd + 2, left = data.getUint16(ifd, endian); left > 0; at += 12, left--) {
        if (data.getUint16(at, endian) == tag) return at + 8;
      }
      return null;
    }

    int? pointer(int? ifd, int tag) => switch (value(ifd, tag)) {
      final at? => data.getUint32(at, endian),
      null => null,
    };
    final exif = pointer(data.getUint32(4, endian), 0x8769);
    final space = value(exif, 0xA001), index = value(pointer(exif, 0xA005), 1);
    if (space == null || index == null) return false;
    return data.getUint16(space, endian) == 0xFFFF && String.fromCharCodes(body, 6 + index, 9 + index) == 'R03';
  }
  return false;
}
