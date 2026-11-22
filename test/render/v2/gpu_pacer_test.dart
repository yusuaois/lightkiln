// 按帧限量（阶段 6 子步骤 h，GpuPacer）：限制积在 GPU 队列里还没做完的渲染工作。
//
// 它只改变「什么时候提交」，不能改变像素：
// ① 光栅化器：积压上限很小时一张覆盖率画布中途要栅格化很多次（在结果上接着画），大画布按格子分开画再拼，
//    结果都与一次画完逐位相同；
// ② 整图渲染、按 tile 渲染：开着（上限很小）与关着逐位相同；
// ③ 记账：攒够一段做一个标记；积压超过上限时提交之前要等最早的标记；交出去之前等全部做完；
// ④ 没有泄漏的图句柄、没有悬着的标记。
// 主机（Skia）上平时是关着的，这里强制打开；真机（Impeller）上默认开着，设备套件的 raster 组跑同一份。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/raster/stroke_rasterizer.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 480, _h = 320;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 这段时间里建了、还没有释放的图句柄
class _LiveImages {
  final _live = Set<ui.Image>.identity();
  final _prevCreate = ui.Image.onCreate, _prevDispose = ui.Image.onDispose;
  int created = 0;

  _LiveImages() {
    ui.Image.onCreate = (image) {
      created++;
      _live.add(image);
    };
    ui.Image.onDispose = _live.remove;
  }

  int get count => _live.length;
  String get sizes => [for (final i in _live) '${i.width}×${i.height}'].join('、');

  void stop() {
    ui.Image.onCreate = _prevCreate;
    ui.Image.onDispose = _prevDispose;
  }
}

/// 一组各种各样的笔画：很长的折线（多块）、在一小块地方来回涂（要接力）、flow < 1、半透明、擦除
List<Stroke> _strokes() {
  final rnd = math.Random(11);
  Stroke s(String id, List<Vec2> pts, {double radius = 14, double flow = 1, double opacity = 1, StrokeMode mode = StrokeMode.paint}) =>
      Stroke(
        id: NodeId(id),
        mode: mode,
        radius: radius,
        hardness: 0.3 + 0.6 * rnd.nextDouble(),
        flow: flow,
        opacity: opacity,
        points: StrokePoints.fromVecs(pts),
      );
  List<Vec2> walk(int n, double step) {
    var p = Vec2(40 + rnd.nextDouble() * (_w - 80), 40 + rnd.nextDouble() * (_h - 80));
    var th = rnd.nextDouble() * 6.28;
    final out = <Vec2>[p];
    for (var i = 0; i < n; i++) {
      th += (rnd.nextDouble() - 0.5) * 0.8;
      p = Vec2((p.x + math.cos(th) * step).clamp(0, _w.toDouble()), (p.y + math.sin(th) * step).clamp(0, _h.toDouble()));
      out.add(p);
    }
    return out;
  }

  return [
    for (var i = 0; i < 10; i++)
      s('long$i', walk(60 + rnd.nextInt(200), 5), radius: 6 + rnd.nextDouble() * 20, flow: i.isEven ? 1 : 0.6),
    // 在一小块地方来回涂：分不开的区域，按 8 块一组接力
    s('scribble', [for (var i = 0; i < 400; i++) Vec2(200 + 30 * math.sin(i * 0.7), 150 + 25 * math.cos(i * 1.3))], radius: 18, flow: 0.5),
    s('soft', walk(90, 6), radius: 30, opacity: 0.5),
    s('erase', walk(120, 6), radius: 16, mode: StrokeMode.erase),
    for (var i = 0; i < 6; i++) s('dot$i', walk(1, 1), radius: 10 + i * 3),
  ];
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    source = CanonicalSource(image, sourceOf(_w, _h));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });
  tearDown(() {
    GpuPacer.debugEnabled = null;
    GpuPacer.debugReset();
  });

  /// 等悬着的标记都完成
  Future<void> quiet() async {
    for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(GpuPacer.debugOutstanding, 0, reason: '标记没有全部完成');
  }

  /// 开着节流（积压上限 [backlogMs]）跑 [body]
  Future<T> paced<T>(double backlogMs, Future<T> Function() body) async {
    GpuPacer.debugReset();
    GpuPacer.debugEnabled = true;
    GpuPacer.backlogMs = backlogMs;
    try {
      final r = await body();
      await quiet();
      return r;
    } finally {
      GpuPacer.debugEnabled = null;
      GpuPacer.debugReset();
    }
  }

  Future<T> unpaced<T>(Future<T> Function() body) async {
    GpuPacer.debugEnabled = false;
    try {
      return await body();
    } finally {
      GpuPacer.debugEnabled = null;
    }
  }

  test('① 光栅化器：积压上限很小时画布中途栅格化很多次，结果逐位相同（整幅、区域、接着画）', () async {
    final r = StrokeRasterizer(shaders);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final strokes = _strokes();
    Future<Uint8List> draw({ui.Rect? region, int? split}) async {
      ui.Image? base;
      if (split != null) base = await r.rasterize(frame, strokes.take(split), region: region);
      final img = await r.rasterize(frame, split == null ? strokes : strokes.skip(split), base: base, region: region);
      base?.dispose();
      final px = await _pixels(img);
      img.dispose();
      return px;
    }

    const region = ui.Rect.fromLTRB(100, 60, 380, 260);
    final whole = await unpaced(draw);
    final part = await unpaced(() => draw(region: region));
    expect(r.debugLastFlushes, 0);
    for (final backlog in [0.001, 1.0, 6.0]) {
      final a = await paced(backlog, () async {
        final px = await draw();
        expect(r.debugLastFlushes, backlog < 1 ? greaterThan(1) : greaterThanOrEqualTo(0), reason: '上限 $backlog ms');
        expect(GpuPacer.debugMarks, greaterThan(0));
        return px;
      });
      expect(listEquals(a, whole), isTrue, reason: '整幅，上限 $backlog ms');
      final b = await paced(backlog, () => draw(region: region));
      expect(listEquals(b, part), isTrue, reason: '区域，上限 $backlog ms');
      final c = await paced(backlog, () => draw(split: 7));
      expect(listEquals(c, whole), isTrue, reason: '接着画，上限 $backlog ms');
    }
  });

  test('① 大画布按格子分开画再拼：与一次画完逐位相同（整幅、区域、接着画）；没有笔画的格子不画', () async {
    final r = StrokeRasterizer(shaders);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final strokes = _strokes();
    Future<Uint8List> draw({ui.Rect? region, int? split, Iterable<Stroke>? only}) async {
      final list = (only ?? strokes).toList();
      ui.Image? base;
      if (split != null) base = await r.rasterize(frame, list.take(split), region: region);
      final img = await r.rasterize(frame, split == null ? list : list.skip(split), base: base, region: region);
      base?.dispose();
      final px = await _pixels(img);
      img.dispose();
      return px;
    }

    // 伸到 frame 外面的区域（覆盖率的 frame 可以比源图大）
    const region = ui.Rect.fromLTRB(-40, 20, 420, 300);
    final whole = await unpaced(draw);
    final part = await unpaced(() => draw(region: region));
    expect(r.debugLastCells, 0);
    // 只在左上角的几笔：别的格子里没有笔画
    final corner = [for (final s in strokes) if ((s.bounds?.right ?? 1e9) < 200 && (s.bounds?.bottom ?? 1e9) < 160) s];
    final cornerRef = corner.isEmpty ? null : await unpaced(() => draw(only: corner));
    StrokeRasterizer.debugSplitMinPixels = 1;
    addTearDown(() => StrokeRasterizer.debugSplitMinPixels = null);
    for (final backlog in [0.01, 2.0]) {
      final a = await paced(backlog, () async {
        final px = await draw();
        expect(r.debugLastCells, greaterThan(1), reason: '上限 $backlog ms：应当分了格');
        return px;
      });
      expect(listEquals(a, whole), isTrue, reason: '整幅，上限 $backlog ms');
      final b = await paced(backlog, () => draw(region: region));
      expect(listEquals(b, part), isTrue, reason: '区域，上限 $backlog ms');
      final c = await paced(backlog, () => draw(split: 9));
      expect(listEquals(c, whole), isTrue, reason: '接着画，上限 $backlog ms');
      if (cornerRef != null) {
        final d = await paced(backlog, () async {
          final px = await draw(only: corner);
          return px;
        });
        expect(listEquals(d, cornerRef), isTrue, reason: '只有一角有笔画，上限 $backlog ms');
      }
    }
  });

  test('② 整图渲染、按 tile 渲染：开着（上限很小）与关着逐位相同', () async {
    final docs = sampleDocs(_w, _h);
    for (final name in ['locals', 'everything', 'retouch']) {
      final doc = docs[name];
      if (doc == null) continue;
      for (final lod in [0, 1]) {
        final req = DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: lod);
        Future<Uint8List> whole() async {
          final res = await DocRenderExecutor(shaders).render(req);
          final px = await _pixels(res.image);
          res.dispose();
          return px;
        }

        Future<Map<TileId, Uint8List>> tiles({bool together = false}) async {
          final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
          final out = <TileId, ui.Image>{};
          final order = <TileId>[];
          await DocRenderExecutor(shaders).renderTiles(
            req,
            layer.tiles.take(8),
            (id, img) {
              out[id] = img;
              order.add(id);
            },
            together: together ? () => true : null,
          );
          expect(order, layer.tiles.take(8).toList(), reason: '按画的顺序交');
          final px = <TileId, Uint8List>{};
          for (final e in out.entries) {
            px[e.key] = await _pixels(e.value);
            e.value.dispose();
          }
          return px;
        }

        final w0 = await unpaced(whole);
        final t0 = await unpaced(tiles);
        final w1 = await paced(0.01, whole);
        final t1 = await paced(0.01, () async {
          final t = await tiles();
          expect(GpuPacer.debugWaits, greaterThan(0), reason: '$name lod $lod：上限很小，应当等过');
          return t;
        });
        // 留到最后一起交（替换过时的 tile 的那一批）
        final t2 = await paced(0.01, () => tiles(together: true));
        expect(listEquals(w1, w0), isTrue, reason: '$name lod $lod 整图');
        expect(t1.keys.toSet(), t0.keys.toSet());
        expect(t2.keys.toSet(), t0.keys.toSet());
        for (final id in t0.keys) {
          expect(listEquals(t1[id], t0[id]), isTrue, reason: '$name lod $lod tile $id');
          expect(listEquals(t2[id], t0[id]), isTrue, reason: '$name lod $lod tile $id（一起交）');
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('③ 记账：攒够一段做标记；积压超过上限时提交之前等最早的标记；交出去之前等全部做完', () async {
    final probe = await drawProbe();
    addTearDown(probe.dispose);
    await paced(20, () async {
      GpuPacer.submitted(probe, 4);
      expect(GpuPacer.debugMarks, 0, reason: '还不够一段');
      expect(GpuPacer.gate, isNull);
      GpuPacer.submitted(probe, 4);
      expect(GpuPacer.debugMarks, 1, reason: '4 + 4 够一段了');
      expect(GpuPacer.gate, isNull, reason: '积压 8，没有超过 20');
      GpuPacer.submitted(probe, 14);
      expect(GpuPacer.debugMarks, 2);
      expect(GpuPacer.gate, isNotNull, reason: '积压 22 > 20');
      // 等待期间提交的 pass 排在后面
      var submitted = false;
      final rec = ui.PictureRecorder();
      ui.Canvas(rec).drawColor(const ui.Color(0xFF336699), ui.BlendMode.src);
      final pic = rec.endRecording();
      final pass = rasterizePass(pic, 8, 8).then((img) {
        submitted = true;
        return img;
      });
      await Future<void>.delayed(Duration.zero);
      expect(submitted, isFalse);
      (await pass).dispose();
      pic.dispose();
      expect(GpuPacer.gate, isNull);
      expect(GpuPacer.debugWaits, 1);
      // 不做标记的记账（deferred 的 pass）：成本算进下一个标记
      GpuPacer.deferred(3);
      expect(GpuPacer.debugMarks, 2);
      final handed = await GpuPacer.settled(probe);
      expect(identical(handed, probe), isTrue);
      expect(GpuPacer.debugOutstanding, 0, reason: '交出去之前全部做完');
      // 笔画画布切成段：至少一段、而且至少是拷一遍底图的 3 倍
      expect(GpuPacer.pieceFull(1, canvasCost: 0.1), isFalse);
      expect(GpuPacer.pieceFull(11, canvasCost: 0.1), isTrue);
      expect(GpuPacer.pieceFull(11, canvasCost: 5), isFalse);
    });
    // 关着的时候什么都不记、不等
    await unpaced(() async {
      GpuPacer.submitted(probe, 1e9);
      expect(GpuPacer.gate, isNull);
      expect(GpuPacer.pieceFull(1e9, canvasCost: 0), isFalse);
      expect(identical(await GpuPacer.settled(probe), probe), isTrue);
    });
  });

  test('④ 开着节流渲染之后没有泄漏的图句柄、没有悬着的标记', () async {
    final doc = sampleDocs(_w, _h)['locals']!;
    final req = DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: 0);
    // 先跑一遍：进程里共用的占位图等一次性的句柄不算
    (await unpaced(() => DocRenderExecutor(shaders).render(req))).dispose();
    final live = _LiveImages();
    addTearDown(live.stop);
    await paced(0.01, () async {
      final res = await DocRenderExecutor(shaders).render(req);
      res.dispose();
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      await DocRenderExecutor(shaders).renderTiles(req, layer.tiles.take(6), (id, img) => img.dispose());
    });
    // 标记是不等的：最后几个的读回（各拿着一张 1×1 的图）可以在渲染返回之后才完成，真机上常常如此
    for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(GpuPacer.debugOutstanding, 0, reason: '节流器还有悬着的标记');
    // 标记归零的时候，排在前面、读回晚到的标记还各拿着一张 1×1 的图（后面的先读完时前面的也算完成）：再等一下。
    // 真的泄漏等多久都不会归零
    for (var i = 0; i < 400 && live.count > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(live.created, greaterThan(20));
    expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放：${live.sizes}');
  });
}

/// 一张 4×4 的小图（给 [GpuPacer.drain] 当「最近的 pass」）
Future<ui.Image> drawProbe() async {
  final rec = ui.PictureRecorder();
  ui.Canvas(rec).drawColor(const ui.Color(0xFF808080), ui.BlendMode.src);
  final pic = rec.endRecording();
  try {
    return await pic.toImage(4, 4);
  } finally {
    pic.dispose();
  }
}
