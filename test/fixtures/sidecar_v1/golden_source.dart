// v1 黄金样本的源图（S8 ②）：1200×800，只用整数运算生成，各平台逐字节相同。
//
// 不要改这个文件：黄金样本是用它渲染的，改了就要重新生成全部黄金样本（见 README.md）。
// 阶段 5b 用同一张源图渲染迁移后的文档，与黄金样本比较（§3.2.9 ④ M2）。
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

const int kGoldenSrcW = 1200, kGoldenSrcH = 800;

/// 物体 A（L 形，偏心）：竖条 + 底边，黄色
bool inObjectA(int x, int y) =>
    (x >= 180 && x < 270 && y >= 150 && y < 420) ||
    (x >= 180 && x < 420 && y >= 340 && y < 420);

/// 诱饵 B：A 关于中心对称的位置上的圆盘（形状不同），青色
bool inDecoyB(int x, int y) {
  final dx = x - (kGoldenSrcW - 1 - 260), dy = y - (kGoldenSrcH - 1 - 320);
  return dx * dx + dy * dy < 90 * 90;
}

/// 角上的物体 C（右上角的小方块），品红
bool inCornerC(int x, int y) => x >= 1140 && x < 1190 && y >= 10 && y < 60;

/// 纹理区（仿制、修复的取样源）：6 px 棋盘格 + 斜纹
bool inTexture(int x, int y) => x >= 600 && x < 800 && y >= 480 && y < 680;

/// 污点：5 个暗色小圆，污点修复 / 修复画笔的目标
const goldenSpots = [(700, 200), (760, 240), (820, 190), (900, 260), (960, 210)];

bool _inSpot(int x, int y) {
  for (final (sx, sy) in goldenSpots) {
    final dx = x - sx, dy = y - sy;
    if (dx * dx + dy * dy < 36) return true;
  }
  return false;
}

/// RGBA，逐像素：色相沿 x 变化，亮度沿 y 从暗到亮（覆盖阴影 / 中间调 / 高光），
/// 每 100 px 一条网格线，再叠上物体、纹理和污点
Uint8List goldenSourceRgba() {
  const w = kGoldenSrcW, h = kGoldenSrcH;
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    // 亮度 20..250（整数）
    final lum = 20 + y * 230 ~/ (h - 1);
    for (var x = 0; x < w; x++) {
      // 色相：6 段折线，0..1535
      final hue = x * 1536 ~/ w;
      final seg = hue ~/ 256, f = hue % 256;
      final (hr, hg, hb) = switch (seg) {
        0 => (255, f, 0),
        1 => (255 - f, 255, 0),
        2 => (0, 255, f),
        3 => (0, 255 - f, 255),
        4 => (f, 0, 255),
        _ => (255, 0, 255 - f),
      };
      // 饱和度约 45%：颜色 = lum × (140 + 115·hue/255) / 255
      var r = lum * (140 + hr * 115 ~/ 255) ~/ 255;
      var g = lum * (140 + hg * 115 ~/ 255) ~/ 255;
      var b = lum * (140 + hb * 115 ~/ 255) ~/ 255;
      if (x % 100 < 2 || y % 100 < 2) {
        r = r * 3 ~/ 5;
        g = g * 3 ~/ 5;
        b = b * 3 ~/ 5;
      }
      if (inTexture(x, y)) {
        final checker = ((x ~/ 6) + (y ~/ 6)).isEven;
        final stripe = (x + y) % 16 < 3;
        final v = stripe ? 40 : (checker ? 200 : 120);
        r = v;
        g = v * 9 ~/ 10;
        b = v * 4 ~/ 5;
      }
      if (inObjectA(x, y)) (r, g, b) = (230, 200, 40);
      if (inDecoyB(x, y)) (r, g, b) = (40, 200, 230);
      if (inCornerC(x, y)) (r, g, b) = (220, 40, 200);
      if (_inSpot(x, y)) (r, g, b) = (25, 20, 15);
      final o = (y * w + x) * 4;
      px[o] = r;
      px[o + 1] = g;
      px[o + 2] = b;
      px[o + 3] = 255;
    }
  }
  return px;
}

Future<ui.Image> goldenSourceImage() {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    goldenSourceRgba(),
    kGoldenSrcW,
    kGoldenSrcH,
    ui.PixelFormat.rgba8888,
    c.complete,
  );
  return c.future;
}
