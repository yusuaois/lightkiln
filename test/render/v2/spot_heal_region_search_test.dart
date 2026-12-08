// 污点修复的搜索只渲染笔画周围、打分进 isolate（阶段 7c）：选到的源点与原来（整层渲染 + 整幅打分）逐个相同。
//
// ① 打分函数：只给搜索读的那一块，与给整幅选到的偏移相同；与原来的打分函数（`helpers/spot_heal_search_head.dart`，
//    改之前的实现原样留着）在同一批图上选到的偏移逐个相同；
// ② 执行器：搜索读回来的那一块像素 ≡ 原来那条路（这一笔下面的文档整层渲染、不带缓存）在同一个 frame 上同一块的
//    像素，逐字节；选到的偏移 ≡ 原来那条路的。一批文档：半径小（frame 是全尺寸）、半径大（frame 不是金字塔的
//    某一层；比手里的图细、比它粗各一种）、笔画在图中间 / 贴边 / 在角上、点一下 / 一条折线、下面已有修饰笔画
//    （仿制、修复，源在别处）、带降噪；源图是一整张图、或者像 RAW 那样全尺寸的像素 + 缩小的一层；
// ③ 带缓存再搜一次：同一个偏移（缓存里是上一次留下的源图区域、补丁）；
// ④ 处处相等的平坦图上各候选同分：取先遇到的（文档注释里写的规则）。原来的实现在这种图上选哪一个由整幅求和的
//    舍入决定，这里只钉新的行为。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/retouch/spot_heal_search.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/spot_heal_search_head.dart';

const _w = 1600, _h = 1200;

Future<Uint8List> _bytes(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

Uint8List _crop(Uint8List rgba, int w, TileRect r) {
  final out = Uint8List(r.width * r.height * 4);
  for (var y = 0; y < r.height; y++) {
    final from = ((r.top + y) * w + r.left) * 4;
    out.setRange(y * r.width * 4, (y + 1) * r.width * 4, rgba, from);
  }
  return out;
}

RetouchStroke _spot(String id, List<Vec2> pts, double radius) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: radius, hardness: 0.6),
  toolId: 'spotHeal',
  toolVersion: 1,
  data: SpotHealData.pending,
);

/// 已有的修饰笔画：仿制、修复各两笔，一笔在图中间、一笔的源在很远的地方
List<RetouchItem> _others() => [
  RetouchStroke(
    stroke: strokeOf('o_clone', const [Vec2(700, 560), Vec2(820, 600), Vec2(900, 640)], radius: 26, hardness: 0.7),
    toolId: 'clone',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(140, -90)),
  ),
  RetouchStroke(
    stroke: strokeOf('o_heal', const [Vec2(760, 640), Vec2(860, 620)], radius: 20, hardness: 0.6),
    toolId: 'heal',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(-160, 70)),
  ),
  RetouchStroke(
    stroke: strokeOf('o_far', const [Vec2(120, 110), Vec2(180, 150)], radius: 18, hardness: 0.8),
    toolId: 'clone',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(900, 700)),
  ),
  RetouchStroke(
    stroke: strokeOf('o_heal2', const [Vec2(1480, 1090), Vec2(1530, 1120)], radius: 14, hardness: 0.6),
    toolId: 'heal',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(-300, -260)),
  ),
];

EditDocument _doc(RetouchStroke spot, {bool others = false, bool denoise = false}) => EditDocument(
  source: sourceOf(_w, _h),
  develop: denoise ? const DevelopParams(denoiseLuma: 50, denoiseColor: 40) : const DevelopParams(),
  retouch: RetouchStack(
    layers: [
      RetouchLayer(id: const NodeId('r_main'), strokes: [if (others) ..._others(), spot]),
    ],
  ),
);

void main() {
  late ShaderRegistry shaders;
  late ui.Image image, level;
  late Uint8List rgba;
  late SourcePixels pixels;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 11, sensorNoise: 3);
    rgba = await _bytes(image);
    pixels = SourcePixels.copyOf(rgba, _w, _h);
    // 像 RAW 那样：手里的图是金字塔的第 1 层，全尺寸的像素挂在它上面
    level = await pyramidLevelFromPixels(shaders, pixels, 1);
    SourcePixels.attach(level, pixels);
  });

  tearDownAll(() {
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.spotScoreInIsolate = true;
    image.dispose();
    level.dispose();
  });

  test('① 打分：只给搜索读的那一块 ≡ 给整幅；与原来的打分函数选到的偏移逐个相同', () {
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final half = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w ~/ 2, _h ~/ 2);
    final halfRgba = Uint8List((_w ~/ 2) * (_h ~/ 2) * 4);
    for (var y = 0; y < _h ~/ 2; y++) {
      for (var x = 0; x < _w ~/ 2; x++) {
        final o = (y * (_w ~/ 2) + x) * 4, i = (2 * y * _w + 2 * x) * 4;
        halfRgba.setRange(o, o + 4, rgba, i);
      }
    }
    final cases = <(String, RasterFrame, Uint8List, Stroke)>[
      ('点一下，半径 6，图中间', frame, rgba, strokeOf('a', const [Vec2(800, 600)], radius: 6)),
      ('折线，半径 7.5', frame, rgba, strokeOf('b', const [Vec2(500, 420), Vec2(540, 450), Vec2(600, 440)], radius: 7.5)),
      ('贴左上角', frame, rgba, strokeOf('c', const [Vec2(9, 12), Vec2(30, 20)], radius: 5)),
      ('贴右下角', frame, rgba, strokeOf('d', const [Vec2(1590, 1188)], radius: 8)),
      ('贴下边的长笔', frame, rgba, strokeOf('e', const [Vec2(300, 1192), Vec2(420, 1180), Vec2(520, 1195)], radius: 4)),
      ('半径 1（最细）', frame, rgba, strokeOf('f', const [Vec2(1000, 300), Vec2(1010, 310)], radius: 1)),
      ('缩小的 frame，半径 16', half, halfRgba, strokeOf('g', const [Vec2(700, 500), Vec2(900, 560)], radius: 16)),
      ('缩小的 frame，半径 40，贴边', half, halfRgba, strokeOf('h', const [Vec2(60, 700), Vec2(100, 900)], radius: 40)),
    ];
    for (final (name, f, px, stroke) in cases) {
      final head = searchSpotHealOffsetHead(rgba: px, frame: f, stroke: stroke);
      final whole = searchSpotHealOffset(rgba: px, frame: f, stroke: stroke);
      final win = spotHealSearchWindow(f, stroke)!;
      final part = searchSpotHealOffset(rgba: _crop(px, f.width, win), frame: f, stroke: stroke, window: win);
      expect(head, isNotNull, reason: name);
      expect(whole, head, reason: '$name：整幅上与原来的打分函数选到的不同');
      expect(part, head, reason: '$name：只给那一块（$win）时选到的不同');
    }
  });

  group('② 执行器：读回来的那一块 ≡ 整层渲染的同一块，选到的偏移 ≡ 原来那条路', () {
    // (名字, 这一笔, 下面有没有别的修饰, 降噪)
    final cases = <(String, RetouchStroke, bool, bool)>[
      ('半径 6（frame 全尺寸），图中间，点一下', _spot('s', const [Vec2(800, 600)], 6), false, false),
      ('半径 7.9，折线，下面有仿制 / 修复', _spot('s', const [Vec2(760, 590), Vec2(800, 610), Vec2(850, 600)], 7.9), true, false),
      ('半径 5，贴左上角，下面有修饰', _spot('s', const [Vec2(140, 120), Vec2(160, 140)], 5), true, false),
      ('半径 8，贴右下角', _spot('s', const [Vec2(1588, 1186)], 8), true, false),
      ('半径 6，带降噪，下面有修饰', _spot('s', const [Vec2(830, 615), Vec2(870, 630)], 6), true, true),
      ('半径 12（frame 1067×800，比手里的图细），下面有修饰', _spot('s', const [Vec2(780, 600), Vec2(840, 630)], 12), true, false),
      ('半径 12，贴上边，带降噪', _spot('s', const [Vec2(900, 14), Vec2(960, 20)], 12), false, true),
      ('半径 30（frame 640×480，比手里的图粗），下面有修饰', _spot('s', const [Vec2(800, 610), Vec2(900, 650)], 30), true, false),
      ('半径 80，贴左边，点一下', _spot('s', const [Vec2(70, 600)], 80), true, false),
    ];
    for (final (name, spot, others, denoise) in cases) {
      for (final raw in [false, true]) {
        test('$name；${raw ? '全尺寸的像素 + 缩小的一层' : '一整张图'}', () async {
          final doc = _doc(spot, others: others, denoise: denoise);
          final source = raw ? CanonicalSource(level, doc.source) : CanonicalSource(image, doc.source);
          final frame = DocRenderExecutor.spotSearchFrame(doc.source, spot.stroke);

          // 原来那条路：这一笔下面的文档整层渲染（不带缓存）、整幅读回、原来的打分函数
          final input = DocRenderExecutor.spotSearchInput(doc, spot.id)!;
          final whole = await DocRenderExecutor(shaders).render(
            DocRenderRequest(
              document: input.below,
              purpose: DocPurpose.historySnapshot,
              source: source,
              canonicalFrame: frame,
            ),
          );
          final wholeRgba = await _bytes(whole.image);
          whole.dispose();
          final want = searchSpotHealOffsetHead(rgba: wholeRgba, frame: frame, stroke: spot.stroke);

          Uint8List? got;
          TileRect? window;
          DocRenderExecutor.debugSpotInput = (px, f, win) {
            expect(f.width, frame.width);
            expect(f.height, frame.height);
            got = px;
            window = win;
          };
          // 一半的用例在 isolate 里打分，一半就地算：两种应当相同
          DocRenderExecutor.spotScoreInIsolate = raw;
          final cache = TileCache(budgetBytes: 512 << 20);
          final ex = DocRenderExecutor(shaders, cache: cache);
          final offset = await ex.searchSpotHeal(doc, spot.id, source);
          DocRenderExecutor.debugSpotInput = null;

          expect(window, spotHealSearchWindow(frame, spot.stroke));
          final ref = _crop(wholeRgba, frame.width, window!);
          var diff = 0;
          for (var i = 0; i < ref.length; i++) {
            if (ref[i] != got![i]) diff++;
          }
          expect(diff, 0, reason: '搜索读回来的那一块（$window，frame ${frame.width}×${frame.height}）与整层渲染的同一块有 $diff 个字节不同');
          expect(offset, want, reason: '选到的源点与原来那条路不同');
          expect(offset, isNotNull);

          // ③ 带着上一次留下的缓存再搜一次
          final again = await ex.searchSpotHeal(doc, spot.id, source);
          expect(again, want, reason: '带缓存再搜一次选到的不同');
          cache.clear();
        });
      }
    }
  });

  test('④ 平坦的图上各候选同分：取先遇到的；只给那一块 ≡ 给整幅', () {
    const w = 400, h = 300;
    final flat = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      flat[i * 4] = 131;
      flat[i * 4 + 1] = 127;
      flat[i * 4 + 2] = 119;
      flat[i * 4 + 3] = 255;
    }
    final frame = RasterFrame.covering(w.toDouble(), h.toDouble(), w, h);
    final stroke = strokeOf('t', const [Vec2(200, 150)], radius: 6);
    final whole = searchSpotHealOffset(rgba: flat, frame: frame, stroke: stroke);
    final win = spotHealSearchWindow(frame, stroke)!;
    final part = searchSpotHealOffset(rgba: _crop(flat, w, win), frame: frame, stroke: stroke, window: win);
    expect(part, whole);
    // 全部候选的分数都是 0：先遇到的是扫描顺序里第一个合格的（最上面一行里最靠左的）
    expect(whole, isNotNull);
    expect(whole!.y, lessThan(0));
    final again = searchSpotHealOffset(rgba: flat, frame: frame, stroke: stroke);
    expect(again, whole);
  });
}
