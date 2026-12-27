import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

/// Encodes 8-bit RGBA to PNG.
///
/// [rgba] is row-major, premultiplied, [width]×[height]. The output is RGB when every alpha is 255,
/// otherwise unpremultiplied RGBA; not interlaced, with an `sRGB` chunk.
///
/// Streams bands of [_kBandRows] rows to zlib, so it needs only a few MB besides the output. The
/// fixed Average filter at [level] 4 is close in size to picking filters per row and much faster.
Uint8List encodePng(Uint8List rgba, int width, int height, {int level = 4}) {
  if (rgba.length != width * height * 4) {
    throw ArgumentError('${rgba.length} bytes do not match $width×$height');
  }
  final opaque = _isOpaque(rgba);
  final bpp = opaque ? 3 : 4;
  final rowBytes = width * bpp;

  final out = BytesBuilder(copy: false);
  out.add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  final ihdr = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8)
    ..setUint8(9, opaque ? 2 : 6);
  _chunk(out, 'IHDR', ihdr.buffer.asUint8List());
  _chunk(out, 'sRGB', Uint8List(1));

  // Collects zlib output and writes an IDAT chunk every _kIdatBytes.
  final pending = BytesBuilder(copy: false);
  void flushIdat({bool all = false}) {
    if (pending.length >= _kIdatBytes || (all && pending.isNotEmpty)) {
      _chunk(out, 'IDAT', pending.takeBytes());
    }
  }

  final zlib = ZLibEncoder(level: level).startChunkedConversion(
    _CallbackSink((data) {
      pending.add(data is Uint8List ? data : Uint8List.fromList(data));
      flushIdat();
    }),
  );

  // Samples of the current and previous row, without alpha or unpremultiplied.
  var cur = Uint8List(rowBytes), prev = Uint8List(rowBytes);
  final stride = rowBytes + 1;
  for (var y0 = 0; y0 < height; y0 += _kBandRows) {
    final rows = y0 + _kBandRows <= height ? _kBandRows : height - y0;
    // A new buffer per band: the zlib sink may keep it without copying.
    final band = Uint8List(rows * stride);
    for (var r = 0; r < rows; r++) {
      _samples(rgba, (y0 + r) * width * 4, width, opaque, cur);
      // Filter type 3 (Average): x − floor((left + up) / 2), with left = 0 at the start of a row.
      var o = r * stride;
      band[o++] = 3;
      for (var i = 0; i < bpp; i++) {
        band[o + i] = cur[i] - (prev[i] >> 1);
      }
      for (var i = bpp; i < rowBytes; i++) {
        band[o + i] = cur[i] - ((cur[i - bpp] + prev[i]) >> 1);
      }
      final t = prev;
      prev = cur;
      cur = t;
    }
    zlib.add(band);
  }
  zlib.close();
  flushIdat(all: true);
  _chunk(out, 'IEND', Uint8List(0));
  return out.takeBytes();
}

/// Rows handed to zlib at a time.
const int _kBandRows = 32;

/// Size of an IDAT chunk.
const int _kIdatBytes = 1 << 20;

bool _isOpaque(Uint8List rgba) {
  for (var i = 3; i < rgba.length; i += 4) {
    if (rgba[i] != 255) return false;
  }
  return true;
}

/// Extracts the samples of one row: drops alpha when opaque, otherwise unpremultiplies, as PNG
/// requires.
void _samples(Uint8List rgba, int offset, int width, bool opaque, Uint8List out) {
  if (opaque) {
    for (var x = 0, s = offset, d = 0; x < width; x++, s += 4, d += 3) {
      out[d] = rgba[s];
      out[d + 1] = rgba[s + 1];
      out[d + 2] = rgba[s + 2];
    }
    return;
  }
  for (var x = 0, s = offset; x < width; x++, s += 4) {
    final a = rgba[s + 3];
    final d = x * 4;
    if (a == 255) {
      out[d] = rgba[s];
      out[d + 1] = rgba[s + 1];
      out[d + 2] = rgba[s + 2];
    } else if (a == 0) {
      out[d] = out[d + 1] = out[d + 2] = 0;
    } else {
      for (var c = 0; c < 3; c++) {
        final v = (rgba[s + c] * 255 + (a >> 1)) ~/ a;
        out[d + c] = v > 255 ? 255 : v;
      }
    }
    out[d + 3] = a;
  }
}

void _chunk(BytesBuilder out, String type, Uint8List data) {
  final head = ByteData(8)..setUint32(0, data.length);
  final t = type.codeUnits;
  for (var i = 0; i < 4; i++) {
    head.setUint8(4 + i, t[i]);
  }
  final headBytes = head.buffer.asUint8List();
  var crc = _crc(0xFFFFFFFF, headBytes, 4, 8);
  crc = _crc(crc, data, 0, data.length) ^ 0xFFFFFFFF;
  out
    ..add(headBytes)
    ..add(data)
    ..add((ByteData(4)..setUint32(0, crc)).buffer.asUint8List());
}

final Uint32List _crcTable = () {
  final t = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
    }
    t[n] = c;
  }
  return t;
}();

int _crc(int crc, Uint8List data, int start, int end) {
  final t = _crcTable;
  for (var i = start; i < end; i++) {
    crc = t[(crc ^ data[i]) & 255] ^ (crc >> 8);
  }
  return crc;
}

class _CallbackSink implements Sink<List<int>> {
  final void Function(List<int> data) onData;
  _CallbackSink(this.onData);

  @override
  void add(List<int> data) => onData(data);

  @override
  void close() {}
}
