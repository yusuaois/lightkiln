import 'dart:io' show ZLibEncoder;
import 'dart:typed_data';

/// 8 位 RGBA（[rgba]：行优先，[width]×[height]）编码成 PNG（阶段 6 子步骤 f：导出的整幅图在 CPU 缓冲里，
/// 不再有一张整幅的 `ui.Image` 可以交给引擎编码）。
///
/// 流式：一次过滤 [_kBandRows] 行、交给 zlib（dart:io 的原生实现），除了输出以外只占几 MB。
///
/// 文件：8 位、非隔行、带 `sRGB` 块（渲染意图 0，与引擎写的一样）。每个 alpha 都是 255 时写成 RGB（颜色
/// 类型 2），否则 RGBA（类型 6）；[rgba] 按预乘 alpha 处理，写 RGBA 时还原成非预乘。导出的图都是不透明的，
/// 所以平时写的是 RGB（引擎写的是 alpha 恒为 255 的 RGBA；解码出来的像素相同）。
///
/// 过滤固定用 Average、zlib 级别 [level] 默认 4：在 24MP 的导出图上量过（主机），28.7 MB / 1.4 s；
/// 逐行在几种过滤里挑（libpng 的启发式）是 28.9 MB / 2.2–2.7 s，级别 6 是 27.5 MB / 5.5 s，
/// 引擎（libpng 级别 6、RGBA）是 30.6 MB / 7.5 s。级别 3 比 4 慢也比 4 大（zlib 在 4 换了匹配策略）
Uint8List encodePng(Uint8List rgba, int width, int height, {int level = 4}) {
  if (rgba.length != width * height * 4) {
    throw ArgumentError('像素数 ${rgba.length} 与 $width×$height 不符');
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

  // zlib 的输出攒到 [_kIdatBytes] 写一个 IDAT 块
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

  // 当前行、上一行的样本（去掉 alpha / 还原预乘之后）
  var cur = Uint8List(rowBytes), prev = Uint8List(rowBytes);
  final stride = rowBytes + 1;
  for (var y0 = 0; y0 < height; y0 += _kBandRows) {
    final rows = y0 + _kBandRows <= height ? _kBandRows : height - y0;
    // 每个条带一个新的缓冲：zlib 的 sink 可以留着它不拷贝
    final band = Uint8List(rows * stride);
    for (var r = 0; r < rows; r++) {
      _samples(rgba, (y0 + r) * width * 4, width, opaque, cur);
      // 过滤类型 3（Average）：x − floor((左 + 上) / 2)，行首的「左」是 0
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

/// 一次交给 zlib 的行数
const int _kBandRows = 32;

/// 一个 IDAT 块的大小（攒够这么多写一块）
const int _kIdatBytes = 1 << 20;

bool _isOpaque(Uint8List rgba) {
  for (var i = 3; i < rgba.length; i += 4) {
    if (rgba[i] != 255) return false;
  }
  return true;
}

/// 一行的样本：不透明时去掉 alpha；否则还原成非预乘（PNG 存的是非预乘）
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
