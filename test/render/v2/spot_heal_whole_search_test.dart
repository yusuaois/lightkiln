// 污点修复的搜索：读的那一块覆盖整个 frame 时（适应窗口时常见）走整层那条路（每段一个整层 pass，再裁出那一块），
// 不一个单元一个补丁。读回的像素必须与按区域那条路逐字节相同（按区域渲染 ≡ 整层渲染），选到的源点因此不变。
//
// ① 一批文档，两条路（`DocRenderExecutor.debugSpotWholeLayer` = false / true）各用一个新的缓存搜一次，再在同一个
//    缓存上各搜一次（第二次整层那条路命中整层的修饰结果，按区域那条路命中补丁）：读回的字节、选到的偏移都相同；
//    文档：下面 0 / 1 / 100 笔修饰；层不透明度 < 1（这一笔所在的层、它下面的层）；两个修饰层；带膜的修复单元；
//    历史画笔（快照带降噪）；降噪开 / 关；frame 正好是金字塔的一层（降噪从全尺寸缩小，§ 降噪的做法 1）；源图是一整张
//    图、或者像 RAW 那样全尺寸的像素 + 缩小的一层；
// ② 自动选路：那一块覆盖整个 frame 时走整层（搜索的记录里 `wholeLayer`），只盖住一部分时按区域；
// ③ 整层那条路与「这一笔下面的文档整层渲染、不带缓存」（原来那条路，spot_heal_region_search_test ②）逐字节相同；
// ④ 搜索用的源图层（不是金字塔一层的 frame）在缓存里只留最近的一个（`TileCache.putSearchLevel`）：两个 frame 搜过之后
//    只剩后一个；同一 frame 再搜照常命中；选到的源点与不留时（`DocRenderExecutor.spotKeepOneSearchLevel` 关）相同。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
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

RetouchStroke _rs(String id, String tool, List<Vec2> pts, double radius, ToolData data, {double hardness = 0.7}) =>
    RetouchStroke(
      stroke: strokeOf(id, pts, radius: radius, hardness: hardness),
      toolId: tool,
      toolVersion: 1,
      data: data,
    );

RetouchStroke _clone(String id, List<Vec2> pts, double r, Vec2 o) => _rs(id, 'clone', pts, r, OffsetToolData(o));
RetouchStroke _heal(String id, List<Vec2> pts, double r, Vec2 o) => _rs(id, 'heal', pts, r, OffsetToolData(o), hardness: 0.6);

/// 这一笔污点修复：点一下（半径 [r]）或一条短折线
RetouchStroke _spot(List<Vec2> pts, double r) => _rs('spot', 'spotHeal', pts, r, SpotHealData.pending, hardness: 0.6);

/// [n] 笔随机的仿制（固定种子）：长短不一、源在附近或很远，散在整张图上，挤在中间的多一些
List<RetouchItem> _manyClones(int n, int seed) {
  final rnd = math.Random(seed);
  return [
    for (var i = 0; i < n; i++)
      () {
        final cx = i.isEven ? 300 + rnd.nextDouble() * 1000 : 60 + rnd.nextDouble() * 1480;
        final cy = i.isEven ? 250 + rnd.nextDouble() * 700 : 60 + rnd.nextDouble() * 1080;
        final len = rnd.nextInt(4);
        final pts = [
          for (var k = 0; k <= len; k++) Vec2(cx + 18.0 * k * math.cos(i * 0.7), cy + 18.0 * k * math.sin(i * 0.7)),
        ];
        final far = rnd.nextInt(5) == 0;
        final o = far
            ? Vec2(rnd.nextDouble() * 1200 - 600, rnd.nextDouble() * 800 - 400)
            : Vec2(rnd.nextDouble() * 120 - 60, rnd.nextDouble() * 120 - 60);
        return _clone('c$i', pts, 6 + rnd.nextDouble() * 24, o);
      }(),
  ];
}

EditDocument _doc({
  required List<RetouchLayer> layers,
  bool denoise = false,
  Map<NodeId, Snapshot> snapshots = const {},
}) => EditDocument(
  source: sourceOf(_w, _h),
  develop: denoise ? const DevelopParams(denoiseLuma: 50, denoiseColor: 40) : const DevelopParams(),
  retouch: RetouchStack(layers: layers),
  snapshots: snapshots,
);

RetouchLayer _layer(String id, List<RetouchItem> strokes, {double opacity = 1}) =>
    RetouchLayer(id: NodeId(id), strokes: strokes, opacity: opacity);

/// 点一下、半径 60（frame 640×480，那一块覆盖整个 frame）
final _dot = _spot(const [Vec2(800, 600)], 60);

/// 一条长折线、半径 16（frame 800×600：正好是金字塔的第 1 层），那一块覆盖整个 frame
final _long = _spot(const [Vec2(560, 520), Vec2(700, 560), Vec2(860, 540), Vec2(1040, 600)], 16);

void main() {
  late ShaderRegistry shaders;
  late ui.Image image, level;
  late SourcePixels pixels;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 21, sensorNoise: 3);
    pixels = SourcePixels.copyOf(await _bytes(image), _w, _h);
    // 像 RAW 那样：手里的图是金字塔的第 1 层，全尺寸的像素挂在它上面
    level = await pyramidLevelFromPixels(shaders, pixels, 1);
    SourcePixels.attach(level, pixels);
  });

  tearDownAll(() {
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.debugSpotWholeLayer = null;
    DocRenderExecutor.spotScoreInIsolate = true;
    image.dispose();
    level.dispose();
  });

  tearDown(() {
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.debugSpotWholeLayer = null;
  });

  /// 用 [path]（true = 整层，false = 按区域）在 [ex] 上搜一次：读回的字节、那一块、偏移
  Future<({Uint8List rgba, TileRect window, Vec2? offset, bool whole})> search(
    DocRenderExecutor ex,
    EditDocument doc,
    CanonicalSource source, {
    bool? path,
  }) async {
    Uint8List? got;
    TileRect? window;
    DocRenderExecutor.debugSpotInput = (px, f, win) {
      got = px;
      window = win;
    };
    DocRenderExecutor.debugSpotWholeLayer = path;
    final offset = await ex.searchSpotHeal(doc, _dot.id, source);
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.debugSpotWholeLayer = null;
    final rec = DocRenderExecutor.debugSpotSearches.last;
    return (rgba: got!, window: window!, offset: offset, whole: rec['wholeLayer'] as bool);
  }

  int diffBytes(Uint8List a, Uint8List b) {
    expect(a.length, b.length);
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) d++;
    }
    return d;
  }

  // (名字, 文档, 这一笔)
  final otherHeal = _heal('h1', const [Vec2(760, 640), Vec2(860, 620)], 20, const Vec2(-160, 70));
  final snapRetouch = RetouchStack(
    layers: [
      _layer('s_main', [
        _clone('sc', const [Vec2(820, 560), Vec2(880, 600)], 22, const Vec2(-120, 40)),
      ]),
    ],
  );
  final cases = <(String, EditDocument Function(RetouchStroke), RetouchStroke)>[
    ('下面没有修饰', (s) => _doc(layers: [_layer('r1', [s])]), _dot),
    ('下面 1 笔仿制', (s) => _doc(layers: [_layer('r1', [..._manyClones(1, 1), s])]), _dot),
    ('下面 100 笔仿制', (s) => _doc(layers: [_layer('r1', [..._manyClones(100, 2), s])]), _dot),
    ('下面 100 笔仿制，带降噪', (s) => _doc(layers: [_layer('r1', [..._manyClones(100, 3), s])], denoise: true), _dot),
    (
      '这一笔所在的层不透明度 0.6（搜索时按不透明），下面一层不透明度 0.5',
      (s) => _doc(
        layers: [
          _layer('r0', _manyClones(12, 4), opacity: 0.5),
          _layer('r1', [..._manyClones(8, 5), s], opacity: 0.6),
        ],
      ),
      _dot,
    ),
    (
      '两个修饰层',
      (s) => _doc(
        layers: [
          _layer('r0', _manyClones(20, 6)),
          _layer('r1', [..._manyClones(20, 7), s]),
        ],
      ),
      _dot,
    ),
    (
      '带膜的修复单元（两笔，一笔的源很远），带降噪',
      (s) => _doc(
        layers: [
          _layer('r1', [
            ..._manyClones(6, 8),
            otherHeal,
            _heal('h2', const [Vec2(1400, 1000), Vec2(1450, 1040)], 14, const Vec2(-900, -700)),
            s,
          ]),
        ],
        denoise: true,
      ),
      _dot,
    ),
    (
      '历史画笔（快照带降噪），文档不带降噪',
      (s) => _doc(
        layers: [
          _layer('r1', [
            ..._manyClones(6, 9),
            _rs('hb', 'history', const [Vec2(700, 520), Vec2(900, 560)], 40, const HistoryToolData(snapshotId: NodeId('h_snap'))),
            s,
          ]),
        ],
        snapshots: {
          const NodeId('h_snap'): HistorySnapshot(
            label: 'snap',
            at: DateTime.utc(2026, 11, 1),
            fromRevision: 1,
            develop: const DevelopParams(denoiseLuma: 30),
            retouch: snapRetouch,
          ),
        },
      ),
      _dot,
    ),
    ('frame 是金字塔的第 1 层，带降噪，下面 30 笔', (s) => _doc(layers: [_layer('r1', [..._manyClones(30, 10), s])], denoise: true), _long),
  ];

  group('① 两条路读回的字节、选到的偏移逐个相同（新的缓存、同一个缓存再搜一次）', () {
    for (final (name, make, spot) in cases) {
      for (final raw in [false, true]) {
        test('$name；${raw ? '全尺寸的像素 + 缩小的一层' : '一整张图'}', () async {
          final doc = make(spot);
          final source = raw ? CanonicalSource(level, doc.source) : CanonicalSource(image, doc.source);
          final frame = DocRenderExecutor.spotSearchFrame(doc.source, spot.stroke);
          final win = spotHealSearchWindow(frame, spot.stroke)!;
          expect(win, TileRect(0, 0, frame.width, frame.height), reason: '这一批用例的那一块都覆盖整个 frame');
          // 一半的用例在 isolate 里打分，一半就地算
          DocRenderExecutor.spotScoreInIsolate = raw;
          addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);

          final cacheR = TileCache(budgetBytes: 512 << 20), cacheW = TileCache(budgetBytes: 512 << 20);
          final exR = DocRenderExecutor(shaders, cache: cacheR), exW = DocRenderExecutor(shaders, cache: cacheW);
          final region = await search(exR, doc, source, path: false);
          final whole = await search(exW, doc, source, path: true);
          expect(region.whole, isFalse);
          expect(whole.whole, isTrue);
          expect(whole.window, region.window);
          final d = diffBytes(whole.rgba, region.rgba);
          expect(d, 0, reason: '整层那条路读回的那一块（${whole.window}，frame ${frame.width}×${frame.height}）与按区域的有 $d 个字节不同');
          expect(whole.offset, region.offset, reason: '选到的源点不同');
          expect(region.offset, isNotNull);

          // 同一个缓存再搜一次（整层的修饰结果 / 补丁都在缓存里）
          final region2 = await search(exR, doc, source, path: false);
          final whole2 = await search(exW, doc, source, path: true);
          expect(diffBytes(region2.rgba, region.rgba), 0, reason: '按区域、带缓存');
          expect(diffBytes(whole2.rgba, region.rgba), 0, reason: '整层、带缓存');
          expect(whole2.offset, region.offset);
          expect(region2.offset, region.offset);
          cacheR.clear();
          cacheW.clear();
        });
      }
    }
  });

  test('② 自动选路：按区域要现算的单元不少于一半、那一块至少占 frame 的四分之一时整层；整层已在缓存里时整层（字节同样相同）', () async {
    final source = CanonicalSource(image, sourceOf(_w, _h));
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);
    bool lastWhole() => DocRenderExecutor.debugSpotSearches.last['wholeLayer']! as bool;

    // 那一块覆盖整个 frame、下面 10 笔都要现算：整层
    final full = _doc(layers: [_layer('r1', [..._manyClones(10, 11), _dot])]);
    final a = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), full, source);
    expect(a.whole, isTrue);

    // 半径 6：frame 是全尺寸，那一块只是笔画周围（不到 frame 的四分之一）：按区域
    final small = _spot(const [Vec2(800, 600)], 6);
    final part = _doc(layers: [_layer('r1', [..._manyClones(10, 11), small])]);
    final frame = DocRenderExecutor.spotSearchFrame(part.source, small.stroke);
    final win = spotHealSearchWindow(frame, small.stroke)!;
    expect(win.area * 4, lessThan(frame.width * frame.height));
    final ex = DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20));
    Uint8List? got;
    DocRenderExecutor.debugSpotInput = (px, _, _) => got = px;
    final o = await ex.searchSpotHeal(part, small.id, source);
    expect(lastWhole(), isFalse);
    final viaWhole = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), part, source, path: true);
    expect(diffBytes(viaWhole.rgba, got!), 0);
    expect(viaWhole.offset, o);
    // 同一个缓存里先按整层搜过（整层修饰结果进了缓存）：之后按规则也走整层，直接取
    await search(ex, part, source, path: true);
    DocRenderExecutor.debugSpotInput = (px, _, _) => got = px;
    expect(await ex.searchSpotHeal(part, small.id, source), o);
    expect(lastWhole(), isTrue, reason: '这一 frame 的整层修饰结果在缓存里');
    expect(diffBytes(viaWhole.rgba, got!), 0);

    // 那一块占 frame 的四分之一以上，但下面的笔都在对角的另一头（按区域一个都不用算）：按区域
    final corner = _spot(const [Vec2(80, 80)], 40);
    final far = [
      for (var i = 0; i < 20; i++)
        _clone('f$i', [Vec2(1300 + 10.0 * (i % 5), 900 + 12.0 * (i ~/ 5))], 12, const Vec2(-40, -30)),
    ];
    expect(far, hasLength(20));
    final cornerDoc = _doc(layers: [_layer('r1', [...far, corner])]);
    final cf = DocRenderExecutor.spotSearchFrame(cornerDoc.source, corner.stroke);
    final cw = spotHealSearchWindow(cf, corner.stroke)!;
    expect(cw.area * 4, greaterThanOrEqualTo(cf.width * cf.height), reason: '那一块至少占四分之一');
    final regionPick = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), cornerDoc, source);
    expect(regionPick.whole, isFalse, reason: '要现算的单元不到一半');
    final forced = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), cornerDoc, source, path: true);
    expect(diffBytes(forced.rgba, regionPick.rgba), 0);
    expect(forced.offset, regionPick.offset);
  });

  test('④ 搜索用的源图层（不是金字塔一层的 frame）只留最近的一个；同一 frame 的下一次照常命中；选到的源点与不留时相同', () async {
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() {
      DocRenderExecutor.spotScoreInIsolate = true;
      DocRenderExecutor.spotKeepOneSearchLevel = true;
    });
    // 半径 12：frame 1067×800；半径 20：640×480——都不是 1600×1200 的金字塔的某一层（800×600、400×300……）
    final a = _spot(const [Vec2(780, 600), Vec2(840, 630)], 12);
    final b = _rs('spot_b', 'spotHeal', const [Vec2(500, 400)], 20, SpotHealData.pending, hardness: 0.6);
    EditDocument docOf(RetouchStroke s) => _doc(layers: [_layer('r1', [..._manyClones(6, 14), s])]);
    final levels = {for (var m = 0, w = _w, h = _h; m < 12; m++, w = (w + 1) ~/ 2, h = (h + 1) ~/ 2) (w, h)};
    List<String> searchLevels(TileCache c) => [
      for (final e in c.sizesOf(CacheKind.sourceLevel))
        if (!e.region && !levels.contains((e.width, e.height))) '${e.width}x${e.height}',
    ];
    final results = <bool, List<Vec2?>>{};
    for (final keepOne in [false, true]) {
      DocRenderExecutor.spotKeepOneSearchLevel = keepOne;
      final cache = TileCache(budgetBytes: 512 << 20);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final source = CanonicalSource(image, sourceOf(_w, _h));
      final got = <Vec2?>[];
      got.add(await ex.searchSpotHeal(docOf(a), a.id, source));
      expect(searchLevels(cache), ['1067x800']);
      got.add(await ex.searchSpotHeal(docOf(b), b.id, source));
      expect(
        searchLevels(cache)..sort(),
        keepOne ? ['640x480'] : ['1067x800', '640x480'],
        reason: keepOne ? '上一个 frame 的层去掉了' : '关着时两层都留着（原来的样子）',
      );
      // 同一个 frame 再搜一次：命中
      got.add(await ex.searchSpotHeal(docOf(b), b.id, source));
      expect(DocRenderExecutor.debugSpotSearches.last['levelCachedBefore'], isTrue);
      // 回到第一个 frame：只留一个时要重建（照样同一个源点）
      got.add(await ex.searchSpotHeal(docOf(a), a.id, source));
      expect(DocRenderExecutor.debugSpotSearches.last['levelCachedBefore'], keepOne ? isFalse : isTrue);
      results[keepOne] = got;
      cache.clear();
    }
    expect(results[true], results[false], reason: '只留一个与不留时选到的源点相同');
    expect(results[true]!.every((o) => o != null), isTrue);
    expect(results[true]![0], results[true]![3]);
  });

  test('③ 整层那条路 ≡ 这一笔下面的文档整层渲染（不带缓存）的同一块', () async {
    final doc = _doc(layers: [_layer('r1', [..._manyClones(40, 12), otherHeal, _dot])], denoise: true);
    final source = CanonicalSource(level, doc.source);
    final frame = DocRenderExecutor.spotSearchFrame(doc.source, _dot.stroke);
    final input = DocRenderExecutor.spotSearchInput(doc, _dot.id)!;
    final ref = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: input.below,
        purpose: DocPurpose.historySnapshot,
        source: source,
        canonicalFrame: frame,
      ),
    );
    final refRgba = await _bytes(ref.image);
    ref.dispose();
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);
    final got = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), doc, source);
    expect(got.whole, isTrue);
    expect(diffBytes(got.rgba, _crop(refRgba, frame.width, got.window)), 0);
  });
}
