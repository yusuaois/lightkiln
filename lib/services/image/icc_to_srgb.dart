import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/color/srgb_lut.dart';

/// Converts the color profile (ICC) of a photo to sRGB.
///
/// Supports RGB profiles with curves and a matrix (Display P3, Adobe RGB, ProPhoto RGB) and gray
/// profiles with one curve. Table-based (`A2B0`) and CMYK profiles are not supported, and such
/// photos are shown as sRGB. Each channel goes through its curve to linear light, then through the
/// matrix to linear sRGB, is clipped to 0–1 and encoded as sRGB. Profiles use XYZ under D50, so the
/// sRGB matrix is that for D50.
///
/// A JPEG without a profile counts as Adobe RGB (1998) when its EXIF has `ColorSpace` 0xFFFF
/// (uncalibrated) and interoperability index `R03`, the optional color space of DCF.
final class IccToSrgb {
  /// Light that each level of each channel adds to linear sRGB: [channel × 768 + level × 3 + output
  /// channel].
  final Int32List _light;

  /// 1.0 in [_light].
  static const _one = 65535 << 8;

  /// Whether the conversion comes from a profile in the file. The engine only converts those.
  final bool embedded;

  IccToSrgb._(this._light, {required this.embedded});

  /// XYZ (D50) → linear sRGB, one channel per row.
  static const _fromXyz = [
    [3.1338561, -1.6168667, -0.4906146],
    [-0.9787684, 1.9161415, 0.0334540],
    [0.0719453, -0.2289914, 1.4052427],
  ];

  /// Adobe RGB (1998): gamma 563/256 and the XYZ of red, green and blue under D50.
  static const _adobeGamma = 563 / 256;
  static const _adobeXyz = [0.60974, 0.31111, 0.01947, 0.20528, 0.62567, 0.06087, 0.14919, 0.06322, 0.74457];

  /// The conversion [file] (JPEG, PNG, TIFF, WebP) needs. Null for sRGB, for damaged or unsupported
  /// profiles, and without a profile unless EXIF says Adobe RGB. EXIF is ignored when there is a
  /// profile.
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
      return null; // Truncated or damaged: read past the end, or the result is not a number
    }
  }

  static Int32List? _read(ByteData icc) {
    final gray = _text(icc, 16) == 'GRAY';
    if (_text(icc, 36) != 'acsp' || _text(icc, 20) != 'XYZ ' || !gray && _text(icc, 16) != 'RGB ') return null;
    ByteData? tag(String name) => _tag(icc, name);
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

  /// Looks up the tag table: name, offset, length.
  static ByteData? _tag(ByteData icc, String name) {
    for (var at = 132, left = icc.getUint32(128); left > 0; at += 12, left--) {
      if (_text(icc, at) != name) continue;
      final start = icc.getUint32(at + 4);
      return ByteData.sublistView(icc, start, start + icc.getUint32(at + 8));
    }
    return null;
  }

  /// The color profile of [file] and what [of] makes of it, for logs: `RGB color profile "Display P3", converted`.
  static String describe(Uint8List file) {
    final conversion = of(file);
    if (conversion != null && !conversion.embedded) return 'Adobe RGB by EXIF, converted';
    var profile = 'damaged color profile';
    try {
      final icc = embeddedIcc(file);
      if (icc == null) return 'no color profile';
      final data = ByteData.sublistView(icc);
      profile = '${_text(data, 16).trim()} color profile';
      profile += ' "${_nameOf(_tag(data, 'desc')!)}"';
    } catch (_) {
      // Damaged, or without a name.
    }
    return '$profile, ${conversion == null ? 'taken as sRGB' : 'converted'}';
  }

  /// The text of a `desc` tag. Version 4 has UTF-16 in several languages, of which this takes the first.
  static String _nameOf(ByteData tag) {
    final List<int> units;
    if (_text(tag, 0) == 'mluc') {
      final length = tag.getUint32(20), start = tag.getUint32(24);
      units = [for (var at = start; at < start + length; at += 2) tag.getUint16(at)];
    } else {
      units = Uint8List.sublistView(tag, 12, 12 + tag.getUint32(8));
    }
    return String.fromCharCodes(units.where((unit) => unit != 0));
  }

  /// Computes [_light] from the curves of the three channels and the XYZ of red, green and blue
  /// ([xyz], empty for gray). Null when they are not usable.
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
      // Equal channels are white, and white maps to white: remove the residue so that grays stay
      // gray.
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

  /// A curve from encoded values to linear light, both 0–1.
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
    // x ≥ d: (a·x + b)^g + e, x < d: c·x + f.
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

  /// Whether the profile is sRGB: every level is off by less than one level, and the primaries by
  /// less than 0.001.
  ///
  /// The primaries are compared before clipping: after it, pure red, green and blue of Display P3
  /// equal those of sRGB.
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

  /// Converts [rgba] in place (8 bits, premultiplied).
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

/// Profiles with curves and a matrix have a few hundred KB at most. Larger ones are table-based.
const _maxIcc = 1 << 20;

/// The color profile in a photo file, null without one. A damaged file throws [RangeError] or
/// [FormatException].
Uint8List? embeddedIcc(Uint8List file) {
  if (file.length < 16) return null;
  final data = ByteData.sublistView(file);
  String text(int at, int length) => String.fromCharCodes(file, at, at + length);

  // JPEG: APP2 with `ICC_PROFILE\0`, part number from 1, number of parts, content. Parts may be out
  // of order.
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

  // PNG chunks: length, name, content, checksum. `iCCP` comes before the image data and holds a
  // name, \0, the compression method and zlib data.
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

  // WebP chunks: name, length, content, padded to even size.
  if (text(0, 4) == 'RIFF' && text(8, 4) == 'WEBP') {
    for (var at = 12; at + 8 <= file.length;) {
      final length = data.getUint32(at + 4, Endian.little);
      if (text(at, 4) == 'ICCP') return Uint8List.sublistView(file, at + 8, at + 8 + length);
      at += 8 + length + (length & 1);
    }
    return null;
  }

  // TIFF: tag 34675 of the first directory.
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

/// The segments before the image data of a JPEG: the marker and the content after the length.
Iterable<(int, Uint8List)> _jpegSegments(Uint8List file) sync* {
  for (var at = 2; ;) {
    // A marker is 0xFF, possibly repeated, followed by a byte other than 0.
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

/// Whether [file] is a JPEG whose EXIF has `ColorSpace` (0xA001) 0xFFFF and `R03` as tag 1 of the
/// interoperability directory. The path is IFD0 → 0x8769 (EXIF) → 0xA005 (interoperability).
bool _taggedAdobeRgb(Uint8List file) {
  if (file.length < 4 || file[0] != 0xFF || file[1] != 0xD8) return false;
  for (final (marker, body) in _jpegSegments(file)) {
    if (marker != 0xE1 || body.length < 14 || String.fromCharCodes(body, 0, 6) != 'Exif\u0000\u0000') continue;
    final data = ByteData.sublistView(body, 6);
    final endian = data.getUint16(0) == 0x4D4D ? Endian.big : Endian.little;
    // Position of the value of [tag] in the directory at [ifd].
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
